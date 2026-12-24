import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Where the next picked photo or file goes.
enum UploadMode: Equatable {
    case here
    case claude(sessionId: String?)
    case clipboard
}

/// The Files tab: the PC's allowed folders, transfers, Send to Claude,
/// clipboard both ways.
struct FilesView: View {
    @EnvironmentObject var files: FilesModel
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var client: RemoteClient
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showImporter = false
    @State private var showCamera = false
    @State private var mode: UploadMode = .here
    @State private var renaming: FileEntry?
    @State private var newName = ""
    @State private var makingFolder = false
    @State private var deleting: FileEntry?
    @State private var claudePicker: ClaudePick?
    @State private var askSource = false
    #if DEBUG
    @State private var shareDemo = false
    #endif

    struct ClaudePick: Identifiable {
        var id: String { entry?.id ?? "new" }
        /// A PC file to tell about; nil = send something from the phone.
        var entry: FileEntry?
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if !files.available {
                    unavailable
                } else {
                    rootsRow
                    actionStrip
                    if !files.transfers.isEmpty { TransfersCard() }
                    searchField
                    if !files.searchedFor.isEmpty { searchResults } else { folder }
                }
            }
            .padding(.horizontal, Pit.margin)
            .padding(.bottom, 120)
        }
        .scrollIndicators(.hidden)
        .refreshable { await files.reload() }
        .background(Pit.canvas.ignoresSafeArea())
        .task(id: files.available) {
            if files.available && files.roots.isEmpty { await files.loadRoots() }
            #if DEBUG
            await applyDebug()
            #endif
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 20, matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            let m = mode
            photoItems = []
            Task { await importPhotos(items, mode: m) }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls { route(url, name: nil, move: false) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { url in if let url { route(url, name: "Photo.jpg", move: true) } }.ignoresSafeArea()
        }
        .sheet(item: $files.preview) { p in PreviewSheet(preview: p) }
        #if DEBUG
        // The Share Extension's screen with made-up items (screenshots only).
        .sheet(isPresented: $shareDemo) {
            ShareView(model: {
                let m = ShareModel(snapshot: SessionSnapshot(sessions: [.init(id: "s1", name: "claude site", status: "busy"),
                                                                        .init(id: "s2", name: "claude api", status: "waiting")], saved: Date()))
                m.things = [SharedThing(file: URL(fileURLWithPath: "/tmp/IMG_2041.HEIC"), name: "IMG_2041.HEIC"),
                            SharedThing(name: "example.com", text: "https://example.com/report")]
                m.loading = false
                m.target = .session(id: "s1", name: "claude site")
                return m
            }())
        }
        #endif
        .sheet(item: $files.share) { s in ActivityView(items: [s.url]) }
        .sheet(item: $claudePicker) { pick in
            SessionPickSheet(title: pick.entry.map { "Tell Claude about \($0.name)" } ?? "Send to Claude") { session in
                claudePicker = nil
                if let e = pick.entry {
                    Task { await files.tellClaude(about: e, session: session) }
                } else {
                    mode = .claude(sessionId: session?.id)
                    askSource = true
                }
            }
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog("What to send?", isPresented: $askSource, titleVisibility: .visible) {
            Button("Photos") { showPhotos = true }
            Button("A file") { showImporter = true }
            if UIImagePickerController.isSourceTypeAvailable(.camera) { Button("Take a photo") { showCamera = true } }
            if UIPasteboard.general.hasImages || UIPasteboard.general.hasStrings {
                Button("The clipboard") { sendClipboardToClaude() }
            }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Rename") { if let e = renaming { Task { await files.rename(e, to: newName) } } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New folder", isPresented: $makingFolder) {
            TextField("Name", text: $newName).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Create") { Task { await files.makeFolder(named: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(deleting.map { "Move \($0.name) to the \(files.root?.kind == "wsl" ? "WSL trash" : "Recycle Bin")?" } ?? "",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Move to \(files.root?.kind == "wsl" ? "trash" : "Recycle Bin") (Face ID)", role: .destructive) {
                if let e = deleting { Task { await files.delete(e) } }
            }
        } message: { Text("You can restore it on the PC.") }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Files").font(.pitTitleXL).foregroundStyle(Pit.ink)
            Spacer()
            if files.busyOp != nil { ProgressView().tint(Pit.ink2) }
            Menu {
                Picker("Sort by", selection: $files.sort) { ForEach(FileSort.allCases) { Text($0.title).tag($0) } }
                Toggle("Reverse order", isOn: Binding(get: { !files.ascending }, set: { files.ascending = !$0 }))
                Toggle("Show hidden files", isOn: $files.showHidden)
                Divider()
                Button { newName = ""; makingFolder = true } label: { Label("New folder", systemImage: "folder.badge.plus") }
                    .disabled(files.root == nil)
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Pit.ink2).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Sort and options")
        }
        .padding(.top, 8)
    }

    private var unavailable: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(client.status == .connected ? "This PC's host doesn't have Files yet" : "Connect to the PC to browse its files")
                .font(.pitTitle).foregroundStyle(Pit.ink)
            Text(client.status == .connected ? "It shows here after the host on the PC is updated." : "Files open once the PC is connected.")
                .font(.pitSubhead).foregroundStyle(Pit.ink2)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).pitCard()
    }

    private var rootsRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(files.roots) { r in
                    let on = r.id == files.root?.id
                    Button {
                        Haptics.selection()
                        Task { await files.open(root: r) }
                    } label: {
                        Label(r.label, systemImage: r.symbol).font(.pitSubhead.weight(.semibold)).lineLimit(1)
                            .padding(.horizontal, 14).frame(minHeight: 40)
                            .foregroundStyle(on ? Pit.onRed : Pit.ink)
                            .background(on ? Pit.red : Pit.surface2, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private var actionStrip: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            Menu {
                Button { mode = .here; showPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                Button { mode = .here; showImporter = true } label: { Label("Files", systemImage: "folder") }
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button { mode = .here; showCamera = true } label: { Label("Camera", systemImage: "camera") }
                }
            } label: { tile("Upload here", "square.and.arrow.up") }
            .disabled(files.root == nil)
            Button { claudePicker = ClaudePick(entry: nil) } label: { tile("Send to Claude", "asterisk", accent: true) }
                .buttonStyle(.plain)
            Menu {
                Button { files.sendClipboard { client.sendClipboardToHost() } } label: { Label("Send phone clipboard to PC", systemImage: "doc.on.clipboard") }
                Button { Task { await files.getClipboard() } } label: { Label("Get PC clipboard", systemImage: "clipboard") }
            } label: { tile("Clipboard", "doc.on.clipboard") }
        }
    }

    private func tile(_ title: String, _ symbol: String, accent: Bool = false) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
            Text(title).font(.pitCaption).lineLimit(1).minimumScaleFactor(0.75)
        }
        .foregroundStyle(accent ? Pit.redInk : Pit.ink)
        .frame(maxWidth: .infinity, minHeight: 64)
        .background(accent ? Pit.redWash : Pit.surface2, in: RoundedRectangle(cornerRadius: Pit.rControl))
        .contentShape(RoundedRectangle(cornerRadius: Pit.rControl))
    }

    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(Pit.ink3)
            TextField(files.path.isEmpty ? "Search \(files.root?.label ?? "")" : "Search this folder", text: $files.query)
                .font(.pitBody).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { files.search() }
            if !files.query.isEmpty {
                Button { files.query = ""; files.clearSearch() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Pit.ink3) }
                    .frame(width: 44, height: 44).accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 14).frame(minHeight: 44)
        .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
    }

    private var crumbsRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                if !files.path.isEmpty {
                    Button { Task { await files.up() } } label: {
                        Image(systemName: "chevron.left").font(.system(size: 15, weight: .bold)).frame(width: 36, height: 36)
                    }
                    .foregroundStyle(Pit.ink).accessibilityLabel("Up one folder")
                }
                ForEach(Array(files.crumbs.enumerated()), id: \.offset) { i, c in
                    if i > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(Pit.ink3) }
                    Button { Task { await files.open(folder: c.path) } } label: {
                        Text(c.name).font(.pitFootnote.weight(i == files.crumbs.count - 1 ? .bold : .regular)).lineLimit(1)
                            .foregroundStyle(i == files.crumbs.count - 1 ? Pit.ink : Pit.ink2).frame(minHeight: 36)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private var folder: some View {
        crumbsRow
        if let error = files.error {
            Text(error.prefix(1).uppercased() + error.dropFirst()).font(.pitSubhead).foregroundStyle(Pit.amberInk)
                .padding(14).frame(maxWidth: .infinity, alignment: .leading).pitCard()
        } else if files.loading && files.entries.isEmpty {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else if files.visible.isEmpty {
            Text("This folder is empty").font(.pitSubhead).foregroundStyle(Pit.ink2).frame(maxWidth: .infinity, minHeight: 100)
        } else {
            list(files.visible)
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        HStack {
            SectionHeader(title: files.searching ? "Searching for “\(files.searchedFor)”" : "\(files.results.count) found for “\(files.searchedFor)”")
            if files.searching { ProgressView().tint(Pit.ink2) }
        }
        if files.results.isEmpty && !files.searching {
            Text("No names match").font(.pitSubhead).foregroundStyle(Pit.ink2).frame(maxWidth: .infinity, minHeight: 80)
        } else {
            list(files.results, showPath: true)
        }
    }

    private func list(_ items: [FileEntry], showPath: Bool = false) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(items) { e in
                FileRow(entry: e, showPath: showPath, thumb: files.thumbs[files.thumbKey(e)])
                    .onAppear { files.thumbnail(for: e) }
                    .contentShape(Rectangle())
                    .onTapGesture { tap(e) }
                    .contextMenu { menu(e) }
                if e.id != items.last?.id { Divider().overlay(Pit.hairline).padding(.leading, 64) }
            }
        }
        .pitCard()
    }

    @ViewBuilder
    private func menu(_ e: FileEntry) -> some View {
        if !e.isDir {
            Button { Task { await files.openFile(e) } } label: { Label("Open", systemImage: "eye") }.disabled(!e.canOpen)
            Button { files.download(e) } label: { Label("Download to phone", systemImage: "arrow.down.circle") }.disabled(!e.canOpen)
        }
        Button { claudePicker = ClaudePick(entry: e) } label: { Label("Tell Claude about it", systemImage: "asterisk") }.disabled(e.isLocked)
        Button { newName = e.name; renaming = e } label: { Label("Rename", systemImage: "pencil") }.disabled(e.isLocked)
        Button(role: .destructive) { deleting = e } label: { Label("Delete (Face ID)", systemImage: "trash") }.disabled(e.isLocked)
    }

    private func tap(_ e: FileEntry) {
        if e.isDir {
            guard !e.isLink else { files.notice = "Links are not followed"; return }
            Haptics.selection()
            Task { await files.open(folder: e.path) }
        } else {
            Task { await files.openFile(e) }
        }
    }

    #if DEBUG
    /// `-pitFiles folder|search|code|photo|send|transfers` for simulator screenshots (mock data).
    private func applyDebug() async {
        guard let what = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["pitFiles"] as? String,
              !files.roots.isEmpty else { return }
        let r = { (id: String) in files.roots.first { $0.id == id } }
        switch what {
        case "folder": if let x = r("dir-site") { await files.open(root: x) }
        case "search": files.query = "wash"; files.search()
        case "code":
            if let x = r("dir-site") { await files.open(root: x) }
            if let e = files.entries.first(where: { $0.name == "app.swift" }) { await files.openFile(e) }
        case "photo":
            if let e = files.entries.first(where: { $0.name == "wash-photo-1.jpg" }) { await files.openFile(e) }
        case "send": claudePicker = ClaudePick(entry: nil)
        case "transfers": files.debugTransfers()
        case "share": shareDemo = true
        default: break
        }
    }
    #endif

    // MARK: Picked items

    private func route(_ url: URL, name: String?, move: Bool) {
        switch mode {
        case .here: files.uploadHere(url, name: name, move: move)
        case .claude(let sid): files.sendToClaude(url, name: name, session: sid.flatMap { id in store.sessions.first { $0.id == id } }, move: move)
        case .clipboard: files.upload(file: url, name: name, to: .clipboard, move: move)
        }
    }

    private func importPhotos(_ items: [PhotosPickerItem], mode m: UploadMode) async {
        for item in items {
            guard let picked = try? await item.loadTransferable(type: PickedFile.self) else {
                files.notice = "Couldn't read one of the photos"
                continue
            }
            mode = m
            route(picked.url, name: picked.url.lastPathComponent, move: true)
        }
    }

    private func sendClipboardToClaude() {
        guard case .claude(let sid) = mode else { return }
        let session = sid.flatMap { id in store.sessions.first { $0.id == id } }
        let pb = UIPasteboard.general
        if pb.hasImages, let png = pb.image?.pngData() {
            let url = files.dirs.temp.appendingPathComponent("clipboard.png")
            try? png.write(to: url)
            files.sendToClaude(url, name: "clipboard.png", session: session, move: true)
        } else if let text = pb.string {
            if let s = session { files.sendText(text, sessionId: s.id, name: s.name) }
            else { store.send(.runAction(requestId: UUID().uuidString, actionId: "claude.new", params: ["prompt": .string(String(text.prefix(4000)))], confirm: false)) }
        }
    }
}

/// One row: icon or thumbnail, name, size and date.
struct FileRow: View {
    let entry: FileEntry
    var showPath = false
    var thumb: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                if let thumb {
                    Image(uiImage: thumb).resizable().scaledToFill().frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(entry.isDir ? Pit.redWash : Pit.surface3).frame(width: 40, height: 40)
                    Image(systemName: entry.isLocked ? "lock.fill" : (entry.isLink ? "arrow.uturn.right" : entry.kind.symbol))
                        .font(.system(size: 17, weight: .semibold)).foregroundStyle(entry.isDir ? Pit.redInk : Pit.ink2)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(.pitBody).foregroundStyle(entry.isHidden ? Pit.ink2 : Pit.ink).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.pitCaption).foregroundStyle(Pit.ink3).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if entry.isDir && !entry.isLink { Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Pit.ink3) }
        }
        .padding(.horizontal, 12).frame(minHeight: 60)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts: [String] = []
        if showPath { parts.append((entry.path as NSString).deletingLastPathComponent.isEmpty ? "/" : (entry.path as NSString).deletingLastPathComponent) }
        if entry.isLocked { parts.append("Sign-in keys: locked") }
        else if entry.isLink { parts.append("Link (not followed)") }
        else if !entry.isDir { parts.append(entry.size.byteText) }
        parts.append(entry.modified.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }
}

/// Uploads and downloads, newest first.
struct TransfersCard: View {
    @EnvironmentObject var files: FilesModel
    @State private var expanded = false

    var body: some View {
        let shown = expanded ? files.transfers : Array(files.transfers.prefix(3))
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SectionHeader(title: "Transfers", dot: files.hasActive ? Pit.go : nil)
                if files.transfers.contains(where: { $0.state == .done }) {
                    Button("Clear done") { files.clearFinished() }.font(.pitCaption).foregroundStyle(Pit.ink2).frame(minHeight: 36)
                }
            }
            .padding(.horizontal, 12).padding(.top, 10)
            ForEach(shown) { t in TransferRow(t: t) }
            if files.transfers.count > 3 {
                Button(expanded ? "Show fewer" : "Show all \(files.transfers.count)") { withAnimation(Motion.snap) { expanded.toggle() } }
                    .font(.pitCaption).foregroundStyle(Pit.ink2).frame(maxWidth: .infinity, minHeight: 40)
            }
        }
        .pitCard()
    }
}

struct TransferRow: View {
    @EnvironmentObject var files: FilesModel
    let t: Transfer

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: t.kind == .upload ? (t.dest == "inbox" ? "asterisk" : "arrow.up.circle") : "arrow.down.circle")
                .font(.system(size: 18, weight: .semibold)).foregroundStyle(color).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(t.name).font(.pitSubhead.weight(.semibold)).foregroundStyle(Pit.ink).lineLimit(1).truncationMode(.middle)
                if t.state == .running || t.state == .queued || t.state == .waiting {
                    ProgressView(value: t.fraction).tint(t.state == .waiting ? Pit.amber : Pit.go)
                }
                Text(status).font(.pitCaption).foregroundStyle(t.state == .failed ? Pit.redInk : Pit.ink3).lineLimit(2)
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .contextMenu {
            if t.state == .done, t.kind == .download, let p = t.finalPath {
                Button { files.share = ShareFile(url: URL(fileURLWithPath: p)) } label: { Label("Share", systemImage: "square.and.arrow.up") }
            }
            Button(role: .destructive) { files.remove(t) } label: { Label(t.state == .done ? "Remove from list" : "Cancel", systemImage: "xmark") }
        }
    }

    private var color: Color {
        switch t.state {
        case .done: return Pit.goInk
        case .failed: return Pit.redInk
        case .waiting: return Pit.amberInk
        default: return Pit.ink2
        }
    }

    private var status: String {
        switch t.state {
        case .queued: return "Waiting to start · \(t.total.byteText)"
        case .running: return "\(t.have.byteText) of \(t.total.byteText)"
        case .waiting: return "Paused at \(t.have.byteText) of \(t.total.byteText): resumes when the PC is back"
        case .done: return t.result ?? "Done"
        case .failed: return t.error.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Failed"
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch t.state {
        case .failed, .waiting:
            Button { files.retry(t) } label: { Image(systemName: "arrow.clockwise").frame(width: 44, height: 44) }
                .foregroundStyle(Pit.ink).accessibilityLabel("Try again")
        case .done where t.pendingMessage != nil:
            Button("Tell") { files.tell(t.id, t.pendingMessage ?? "") }.font(.pitCaption.weight(.bold)).foregroundStyle(Pit.redInk).frame(minWidth: 44, minHeight: 44)
        case .done where t.kind == .download:
            Button { if let p = t.finalPath { files.share = ShareFile(url: URL(fileURLWithPath: p)) } } label: {
                Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
            }
            .foregroundStyle(Pit.ink).accessibilityLabel("Share or save")
        default:
            EmptyView()
        }
    }
}

/// Pick a running Claude session (or a new one).
struct SessionPickSheet: View {
    @EnvironmentObject var store: PitWallStore
    let title: String
    let onPick: (AgentSession?) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { onPick(nil) } label: { Label("Start a new Claude session with it", systemImage: "plus.circle.fill").foregroundStyle(Pit.redInk) }
                        .frame(minHeight: 44)
                }
                Section("Running sessions") {
                    let claude = store.sessions.filter { $0.tool == .claude }
                    if claude.isEmpty { Text("No Claude sessions are running").foregroundStyle(Pit.ink2) }
                    ForEach(claude) { s in
                        Button { onPick(s) } label: {
                            HStack {
                                Circle().fill(s.isWaiting ? Pit.amber : (s.isBusy ? Pit.go : Pit.idle)).frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.name).foregroundStyle(Pit.ink)
                                    if s.isWaiting {
                                        Text("Waiting on a prompt: the file goes now, the message after you answer").font(.pitCaption).foregroundStyle(Pit.amberInk)
                                    } else if let cwd = s.cwd {
                                        Text(cwd).font(.pitCaption).foregroundStyle(Pit.ink3).lineLimit(1).truncationMode(.head)
                                    }
                                }
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Pit.canvas)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
    }
}

/// A file opened from the PC: code and text in the colored viewer, the rest in Quick Look.
struct PreviewSheet: View {
    @EnvironmentObject var files: FilesModel
    @Environment(\.dismiss) private var dismiss
    let preview: FilePreview

    var body: some View {
        if preview.kind.isTextual {
            NavigationStack {
                CodeView(url: preview.url, name: preview.name, partial: preview.partial)
                    .navigationTitle(preview.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                        if !preview.partial {
                            ToolbarItem(placement: .topBarTrailing) {
                                ShareLink(item: preview.url) { Image(systemName: "square.and.arrow.up") }
                            }
                        }
                    }
            }
            .preferredColorScheme(.dark)
        } else if preview.kind == .image, let image = UIImage(contentsOfFile: preview.url.path) {
            NavigationStack {
                ImageViewer(image: image)
                    .navigationTitle(preview.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                        ToolbarItem(placement: .topBarTrailing) {
                            ShareLink(item: preview.url) { Image(systemName: "square.and.arrow.up") }
                        }
                    }
            }
            .preferredColorScheme(.dark)
        } else {
            QuickLookView(url: preview.url).ignoresSafeArea()
        }
    }
}

/// A photo from the PC, fitted to the screen; pinch or double-tap to zoom.
struct ImageViewer: View {
    let image: UIImage
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            ScrollView([.horizontal, .vertical]) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width * scale, height: geo.size.height * scale)
            }
            .defaultScrollAnchor(.center)
            .scrollDisabled(scale == 1)
            .gesture(MagnifyGesture()
                .onChanged { scale = min(max(base * $0.magnification, 1), 6) }
                .onEnded { _ in base = scale })
            .onTapGesture(count: 2) {
                withAnimation(.snappy) { scale = scale > 1 ? 1 : 2.5; base = scale }
            }
        }
        .background(Color.black)
        .accessibilityElement()
        .accessibilityLabel("Photo")
        .accessibilityHint("Pinch or double-tap to zoom")
    }
}

struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        return UINavigationController(rootViewController: ql)
    }

    func updateUIViewController(_ vc: UINavigationController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// Takes one photo; hands back a JPEG file.
struct CameraPicker: UIViewControllerRepresentable {
    let done: (URL?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = .camera
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ p: CameraPicker) { parent = p }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            var url: URL?
            if let img = info[.originalImage] as? UIImage, let jpg = img.jpegData(compressionQuality: 0.9) {
                let u = FileManager.default.temporaryDirectory.appendingPathComponent("Photo-\(Int(Date().timeIntervalSince1970)).jpg")
                if (try? jpg.write(to: u)) != nil { url = u }
            }
            parent.done(url)
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.done(nil)
            parent.dismiss()
        }
    }
}

/// A photo or video from the picker, copied out as a file (original format).
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedFile(url: copy($0.file)) }
        FileRepresentation(importedContentType: .image) { try PickedFile(url: copy($0.file)) }
    }

    private static func copy(_ src: URL) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(src.lastPathComponent)
        try FileManager.default.copyItem(at: src, to: dest)
        return dest
    }
}
