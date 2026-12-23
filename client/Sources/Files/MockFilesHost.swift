#if DEBUG
import CryptoKit
import UIKit

/// An in-memory PC for tests and simulator screenshots: answers the Files
/// messages the way host-win/WinRemoteHost/Files/FilesService.cs does
/// (roots, list, search, thumbnails, chunked download and upload with
/// resume, Face ID for delete and overwrite). Made-up files only.
@MainActor
final class MockFilesHost: FilesTransport {
    var onMessage: ((UInt8, Data) -> Void)?

    struct Node {
        var data: Data
        var isDir: Bool
        var mtime: Date
        /// Shown size for big made-up files whose bytes aren't kept.
        var fakeSize: Int64?
    }

    /// root id -> relative path -> node ("" is the root folder).
    var files: [String: [String: Node]] = [:]
    var rootList: [FileRootItem] = []
    let confirmKey: Data
    /// Messages stop flowing (a dropped connection) once this many upload bytes are stored.
    var dropUploadAfter: Int64?
    var dropped = false
    var clipboardText: String? = "Copied on the PC"
    private(set) var sentTypes: [UInt8] = []
    private var downloads: [String: (root: String, path: String)] = [:]
    private var uploads: [String: (root: String, dir: String, name: String, size: Int64, dest: String, data: Data)] = [:]
    private var pending: [String: (nonce: Data, action: String, params: [String: String])] = [:]
    private var tempFiles: [String: Data] = [:]

    init(pairingKey: Data = Data(repeating: 7, count: 32)) {
        confirmKey = ConfirmProof.deriveKey(pairingKey: pairingKey)
    }

    func ensureReady() async throws {
        if dropped { throw FilesFailure.notConnected }
    }

    func send(_ type: UInt8, _ payload: Data) {
        guard !dropped else { return }
        sentTypes.append(type)
        switch type {
        case MessageType.filesRequest.rawValue: request(payload)
        case MessageType.filesRead.rawValue: read(payload)
        case MessageType.filesUpload.rawValue: chunk(payload)
        default: break
        }
    }

    /// Deliver like the network: later, on the main actor.
    private func out(_ type: MessageType, _ body: Data) {
        Task { @MainActor [weak self] in
            guard let self, !self.dropped else { return }
            self.onMessage?(type.rawValue, body)
        }
    }

    private func reply(_ id: String, _ op: String, ok: Bool = true, result: [String: JSONValue]? = nil, error: String? = nil) {
        var body: [String: JSONValue] = ["id": .string(id), "op": .string(op), "ok": .bool(ok)]
        if let result { body["result"] = .object(result) }
        if let error { body["error"] = .string(error) }
        out(.filesReply, FilesWire.request(body))
    }

    private func entry(_ name: String, _ path: String?, _ n: Node) -> JSONValue {
        var o: [String: JSONValue] = [
            "name": .string(name), "dir": .bool(n.isDir), "size": .number(Double(n.fakeSize ?? Int64(n.data.count))),
            "mtime": .number((n.mtime.timeIntervalSince1970 * 1000).rounded()), "link": .bool(false),
            "locked": .bool(name == ".credentials.json" || name == ".env"), "hidden": .bool(name.hasPrefix(".")),
        ]
        if let path { o["path"] = .string(path) }
        return .object(o)
    }

    private func children(_ root: String, _ dir: String) -> [(String, String, Node)] {
        (files[root] ?? [:]).compactMap { p, n in
            guard !p.isEmpty else { return nil }
            let parent = (p as NSString).deletingLastPathComponent
            return parent == dir ? ((p as NSString).lastPathComponent, p, n) : nil
        }
    }

    private func request(_ payload: Data) {
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: payload), let id = v["id"]?.string, let op = v["op"]?.string else { return }
        let root = v["root"]?.string ?? ""
        let path = v["path"]?.string ?? ""
        func bad(_ e: String) { reply(id, op, ok: false, error: e) }
        if path.split(separator: "/").contains("..") || path.hasPrefix("/") { return bad("bad path") }
        switch op {
        case "roots":
            reply(id, op, result: ["roots": .array(rootList.map { r in
                var o: [String: JSONValue] = ["id": .string(r.id), "label": .string(r.label), "kind": .string(r.kind)]
                if let w = r.wslPath { o["wslPath"] = .string(w) }
                return .object(o)
            })])
        case "list":
            guard files[root]?[path]?.isDir == true else { return bad(files[root] == nil ? "unknown folder" : "not found") }
            reply(id, op, result: ["entries": .array(children(root, path).map { entry($0.0, nil, $0.2) })])
        case "search":
            let q = (v["query"]?.string ?? "").lowercased()
            let hits = (files[root] ?? [:]).filter { p, _ in
                !p.isEmpty && (path.isEmpty || p.hasPrefix(path + "/")) && (p as NSString).lastPathComponent.lowercased().contains(q)
            }.sorted { $0.key < $1.key }
            out(.filesProgress, FilesWire.request(["id": .string(id), "op": .string("search"),
                                                   "items": .array(hits.map { entry(($0.key as NSString).lastPathComponent, $0.key, $0.value) })]))
            reply(id, op, result: ["done": .bool(true), "count": .number(Double(hits.count)), "cancelled": .bool(false)])
        case "cancel":
            reply(id, op, result: [:])
        case "thumb":
            guard let n = files[root]?[path], !n.isDir else { return bad("not found") }
            let img = UIImage(data: n.data) ?? Self.swatch(path)
            reply(id, op, result: ["jpeg": .string(img.jpegData(compressionQuality: 0.7)?.base64EncodedString() ?? ""),
                                   "width": .number(Double(img.size.width)), "height": .number(Double(img.size.height))])
        case "mkdir":
            let name = v["name"]?.string ?? ""
            guard !name.isEmpty, !name.contains("/"), name != "..", name != "." else { return bad("bad name") }
            let p = path.isEmpty ? name : path + "/" + name
            guard files[root]?[p] == nil else { return bad("that name is taken") }
            files[root]?[p] = Node(data: Data(), isDir: true, mtime: Date())
            reply(id, op, result: ["root": .string(root), "path": .string(p)])
        case "rename":
            let name = v["name"]?.string ?? ""
            guard let n = files[root]?[path], !path.isEmpty else { return bad("not found") }
            let p = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
            guard files[root]?[p] == nil else { return bad("that name is taken") }
            files[root]?[path] = nil
            files[root]?[p] = n
            reply(id, op, result: ["root": .string(root), "path": .string(p)])
        case "delete":
            guard files[root]?[path] != nil, !path.isEmpty else { return bad("not found") }
            guard proof(v, id: id, op: op, action: FilesWire.deleteAction, params: ["root": root, "path": path],
                        summary: "Move \((path as NSString).lastPathComponent) to the Recycle Bin") else { return }
            for k in (files[root] ?? [:]).keys where k == path || k.hasPrefix(path + "/") { files[root]?[k] = nil }
            reply(id, op, result: ["root": .string(root), "path": .string(path), "movedTo": .string("Recycle Bin")])
        case "download":
            guard let n = files[root]?[path], !n.isDir else { return bad("not found") }
            let dl = FilesWire.newToken()
            downloads[dl] = (root, path)
            reply(id, op, result: ["dl": .string(dl), "size": .number(Double(n.data.count)),
                                   "mtime": .number((n.mtime.timeIntervalSince1970 * 1000).rounded()),
                                   "name": .string((path as NSString).lastPathComponent)])
        case "close":
            if let dl = v["dl"]?.string { downloads[dl] = nil; tempFiles[dl] = nil }
            reply(id, op, result: [:])
        case "uploadBegin":
            guard let up = v["up"]?.string, let size = v["size"]?.double, let name = v["name"]?.string else { return bad("bad request") }
            let dest = v["dest"]?.string ?? "folder"
            var r = root, dir = path
            if dest == "inbox" { r = "wsl-home"; dir = "cwb-inbox/" + (v["session"]?.string.map { Self.clean($0) } ?? "new-session") }
            if let u = uploads[up], u.size == Int64(size), u.name == name {
                reply(id, op, result: ["up": .string(up), "have": .number(Double(u.data.count)), "root": .string(r), "path": .string(dir)])
                return
            }
            uploads[up] = (r, dir, name, Int64(size), dest, Data())
            reply(id, op, result: ["up": .string(up), "have": .number(0), "root": .string(r), "path": .string(dir)])
        case "uploadFinish":
            guard let up = v["up"]?.string, let u = uploads[up] else { return bad("no such upload") }
            guard Int64(u.data.count) == u.size else { return bad("not all of it arrived yet") }
            if let sha = v["sha256"]?.string, sha != SHA256.hash(data: u.data).map({ String(format: "%02x", $0) }).joined() {
                uploads[up] = nil
                return bad("the file arrived damaged (checksum mismatch); send it again")
            }
            if u.dest == "clipboard" {
                uploads[up] = nil
                return reply(id, op, result: ["clipboard": .bool(true)])
            }
            var name = u.dest == "inbox" ? "20261223-141502-" + Self.clean(u.name) : u.name
            let target = { (n: String) in u.dir.isEmpty ? n : u.dir + "/" + n }
            var replaced = false
            if files[u.root]?[target(name)] != nil {
                if v["overwrite"]?.bool == true {
                    guard proof(v, id: id, op: op, action: FilesWire.overwriteAction,
                                params: ["root": u.root, "path": target(name), "up": up], summary: "Replace \(name) on the PC") else { return }
                    replaced = true
                } else {
                    let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                    var i = 2
                    while files[u.root]?[target(name)] != nil { name = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"; i += 1 }
                }
            }
            if files[u.root] == nil { files[u.root] = ["": Node(data: Data(), isDir: true, mtime: Date())] }
            var acc = ""
            for part in u.dir.split(separator: "/") {
                acc = acc.isEmpty ? String(part) : acc + "/" + part
                if files[u.root]?[acc] == nil { files[u.root]?[acc] = Node(data: Data(), isDir: true, mtime: Date()) }
            }
            files[u.root]?[target(name)] = Node(data: u.data, isDir: false, mtime: Date())
            uploads[up] = nil
            var result: [String: JSONValue] = ["root": .string(u.root), "path": .string(target(name)), "name": .string(name),
                                               "size": .number(Double(u.size)), "replaced": .bool(replaced)]
            if u.root == "wsl-home" {
                let wsl = "/home/demo/" + target(name)
                result["wslPath"] = .string(wsl)
                if u.dest == "inbox" { result["message"] = .string("Look at this file: " + wsl) }
            }
            reply(id, op, result: result)
        case "locate":
            guard files[root]?[path] != nil else { return bad("not found") }
            let base = rootList.first { $0.id == root }?.wslPath ?? "/home/demo"
            let wsl = path.isEmpty ? base : base + "/" + path
            reply(id, op, result: ["root": .string(root), "path": .string(path), "wslPath": .string(wsl), "message": .string("Look at this file: " + wsl)])
        case "uploadCancel":
            if let up = v["up"]?.string { uploads[up] = nil }
            reply(id, op, result: [:])
        case "screenshot", "clipboardGet":
            if op == "clipboardGet", let t = clipboardText { return reply(id, op, result: ["text": .string(t)]) }
            let png = Self.swatch("screen").pngData() ?? Data()
            let dl = FilesWire.newToken()
            tempFiles[dl] = png
            reply(id, op, result: ["dl": .string(dl), "size": .number(Double(png.count)), "name": .string("PC screenshot.png"),
                                   "width": .number(1920), "height": .number(1080), "image": .bool(true)])
        default:
            bad("unknown op")
        }
    }

    /// Face ID: first call asks, second checks the proof over this id, action and params.
    private func proof(_ v: JSONValue, id: String, op: String, action: String, params: [String: String], summary: String) -> Bool {
        guard let given = v["proof"]?.string else {
            let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            pending[id] = (nonce, action, params)
            out(.filesReply, FilesWire.request(["id": .string(id), "op": .string(op), "ok": .bool(false), "needsConfirm": .bool(true),
                                                "nonce": .string(nonce.hexString), "summary": .string(summary), "action": .string(action)]))
            return false
        }
        guard let p = pending.removeValue(forKey: id), p.action == action, p.params == params, v["nonce"]?.string == p.nonce.hexString,
              ConfirmProof.proof(confirmKey: confirmKey, nonce: p.nonce, id: id, action: action, params: params).hexString == given else {
            reply(id, op, ok: false, error: "confirmation refused (bad or expired proof)")
            return false
        }
        return true
    }

    private func read(_ payload: Data) {
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: payload), let dl = v["dl"]?.string,
              let off = v["offset"]?.double, let len = v["length"]?.double else { return }
        let data: Data
        if let t = tempFiles[dl] { data = t }
        else if let d = downloads[dl], let n = files[d.root]?[d.path] { data = n.data }
        else {
            out(.filesData, FilesWire.encodeChunk(["dl": dl, "error": "no such download"], Data()))
            return
        }
        let start = min(Int(off), data.count)
        let end = min(start + min(Int(len), FilesWire.maxChunk), data.count)
        let piece = data.subdata(in: (data.startIndex + start)..<(data.startIndex + end))
        struct H: Encodable { var dl: String; var offset: Int64; var eof: Bool }
        out(.filesData, FilesWire.encodeChunk(H(dl: dl, offset: Int64(start), eof: end >= data.count), piece))
    }

    private func chunk(_ payload: Data) {
        guard let (h, data) = FilesWire.decodeChunk(payload), let header = try? JSONDecoder().decode(UploadChunkHeader.self, from: h),
              var u = uploads[header.up] else { return }
        struct Ack: Encodable { var up: String; var have: Int64; var error: String? }
        guard header.offset == Int64(u.data.count) else {
            out(.filesProgress, (try? JSONEncoder().encode(Ack(up: header.up, have: Int64(u.data.count), error: "out of order"))) ?? Data())
            return
        }
        u.data.append(data)
        uploads[header.up] = u
        if let limit = dropUploadAfter, Int64(u.data.count) >= limit {
            dropped = true
            return
        }
        out(.filesProgress, (try? JSONEncoder().encode(Ack(up: header.up, have: Int64(u.data.count), error: nil))) ?? Data())
    }

    static func clean(_ s: String) -> String {
        let mapped = s.unicodeScalars.map { c -> Character in
            (c.isASCII && (CharacterSet.alphanumerics.contains(c) || c == "." || c == "_" || c == "-")) ? Character(c) : "-"
        }
        var out = String(mapped)
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return out.isEmpty ? "file" : out
    }

    /// A made-up picture (gradient), so thumbnails and screenshots show something.
    static func swatch(_ seed: String) -> UIImage {
        let hue = CGFloat(seed.stableHash % 360) / 360
        let size = seed == "screen" ? CGSize(width: 1920, height: 1080) : CGSize(width: 240, height: 180)
        return UIGraphicsImageRenderer(size: size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { ctx in
            let colors = [UIColor(hue: hue, saturation: 0.6, brightness: 0.9, alpha: 1).cgColor,
                          UIColor(hue: hue + 0.15, saturation: 0.7, brightness: 0.4, alpha: 1).cgColor] as CFArray
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(g, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            UIColor.white.withAlphaComponent(0.25).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: size.width * 0.55, y: size.height * 0.2, width: size.height * 0.5, height: size.height * 0.5))
        }
    }

    /// The demo PC used by DEBUG screenshots.
    static func demo() -> MockFilesHost {
        let h = MockFilesHost()
        h.rootList = [
            FileRootItem(id: "downloads", label: "Downloads", kind: "windows", wslPath: "/mnt/c/Users/demo/Downloads"),
            FileRootItem(id: "desktop", label: "Desktop", kind: "windows", wslPath: "/mnt/c/Users/demo/Desktop"),
            FileRootItem(id: "documents", label: "Documents", kind: "windows", wslPath: "/mnt/c/Users/demo/Documents"),
            FileRootItem(id: "wsl-home", label: "WSL home", kind: "wsl", wslPath: "/home/demo"),
            FileRootItem(id: "dir-site", label: "site", kind: "wsl", wslPath: "/home/demo/projects/site"),
        ]
        let now = Date()
        func n(_ s: String, _ ago: TimeInterval, size: Int64? = nil) -> Node { Node(data: Data(s.utf8), isDir: false, mtime: now - ago, fakeSize: size) }
        func img(_ seed: String, _ ago: TimeInterval) -> Node { Node(data: swatch(seed).jpegData(compressionQuality: 0.8) ?? Data(), isDir: false, mtime: now - ago) }
        let dir = Node(data: Data(), isDir: true, mtime: now - 3600)
        h.files["downloads"] = [
            "": dir, "Receipts": dir, "Receipts/march.pdf": n("%PDF-1.4", 86_400 * 3, size: 182_044),
            "wash-photo-1.jpg": img("wash-photo-1", 600), "wash-photo-2.jpg": img("wash-photo-2", 1800),
            "storefront.png": img("storefront", 7200), "quarterly-report.pdf": n("%PDF-1.4", 86_400, size: 2_481_220),
            "installer.zip": n("PK", 86_400 * 9, size: 148_220_311), "notes.txt": n("Shopping list\n- towels\n- wax\n", 300),
        ]
        h.files["desktop"] = ["": dir, "screenshot-0412.png": img("screenshot-0412", 120), "todo.md": n("# Today\n\n- [ ] ship files tab\n", 60)]
        h.files["documents"] = ["": dir, "Taxes": dir, "Contracts": dir, "budget.csv": n("month,amount\nJan,120\nFeb,140\n", 86_400 * 20)]
        let code = """
        import Foundation

        /// Greets the PC.
        struct Greeter {
            let name: String
            func hello() -> String { "Hello, \\(name)!" } // says hi
        }

        let count = 42
        print(Greeter(name: "PC").hello(), count)
        """
        h.files["wsl-home"] = ["": dir, "cwb-inbox": dir, "projects": dir, "projects/site": dir, ".env": n("X=1", 100),
                               "projects/site/app.swift": n(code, 900), "projects/site/README.md": n("# Site\n", 4000)]
        h.files["dir-site"] = ["": dir, "app.swift": n(code, 900), "README.md": n("# Site\n", 4000), "src": dir,
                               "src/server.ts": n("export const port = 8080;\n", 5000), "package.json": n("{\n  \"name\": \"site\"\n}\n", 9000)]
        return h
    }
}
#endif
