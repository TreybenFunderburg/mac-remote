import Foundation
import Security
import CryptoKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// The host's pairing secret and TLS identity (protocol v2, the same scheme
/// as host-win/Shared/Pairing.cs and client WindowsHost.swift):
///
///   link: mrw2://<host>:<port>?k=<base32 32-byte key>&pin=<hex SHA-256 of the cert's SPKI>&os=mac
///   TLS 1.3 with a self-signed P-256 certificate; the phone pins its SPKI.
///   host -> authChallenge [u8 2][32-byte nonce]
///   phone -> hello [u8 2][HMAC-SHA256(key, "mrw2" || nonce || pin)][u32 clientCaps]
///
/// Files (folder 0700, files 0600): pairing.key (the 32 raw key bytes) and
/// identity.p12 (certificate and private key, passphrase derived from the
/// key). The identity is imported into memory only: no keychain is touched,
/// so it works at login, over ssh, and with a locked login keychain.
public final class PairingStore {
    public let key: Data
    public let identity: SecIdentity
    public let pin: Data
    let dir: URL

    public init(dir: URL) throws {
        self.dir = dir
        try HostPaths.makePrivateDir(dir)
        let keyURL = dir.appendingPathComponent("pairing.key")
        let p12URL = dir.appendingPathComponent("identity.p12")
        key = try PairingStore.loadOrCreateKey(keyURL)
        let pass = PairingStore.passphrase(key)
        if !FileManager.default.fileExists(atPath: p12URL.path) {
            try PairingStore.makeIdentity(at: p12URL, passphrase: pass, workDir: dir)
        }
        let p12 = try Data(contentsOf: p12URL)
        identity = try PairingStore.importIdentity(p12, passphrase: pass)
        guard let pin = PairingStore.pin(of: identity) else { throw PairingError.badIdentity }
        self.pin = pin
    }

    enum PairingError: Error, CustomStringConvertible {
        case openssl(Int32), importFailed(OSStatus), badIdentity, badKeyFile
        var description: String {
            switch self {
            case .openssl(let c): return "openssl exited \(c)"
            case .importFailed(let s): return "identity import failed (\(s))"
            case .badIdentity: return "the identity is not a P-256 certificate"
            case .badKeyFile: return "pairing.key is not 32 bytes"
            }
        }
    }

    // MARK: Key

    static func loadOrCreateKey(_ url: URL) throws -> Data {
        if let data = try? Data(contentsOf: url) {
            guard data.count == 32 else { throw PairingError.badKeyFile }
            return data
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { throw PairingError.badKeyFile }
        let data = Data(bytes)
        try writePrivate(data, to: url)
        return data
    }

    /// A new key: every paired phone must scan the new QR. The certificate
    /// (and so the pin) stays.
    public static func resetKey(dir: URL) throws {
        let keyURL = dir.appendingPathComponent("pairing.key")
        let p12URL = dir.appendingPathComponent("identity.p12")
        try? FileManager.default.removeItem(at: keyURL)
        // The p12 passphrase comes from the key: re-make the identity too.
        try? FileManager.default.removeItem(at: p12URL)
    }

    static func writePrivate(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.write(contentsOf: data)
    }

    static func passphrase(_ key: Data) -> String {
        Data(SHA256.hash(data: Data("cwb-p12".utf8) + key)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Identity

    /// A self-signed P-256 certificate made with the system's openssl. The
    /// key file lives only inside a 0700 temp folder for the second it takes.
    static func makeIdentity(at p12: URL, passphrase: String, workDir: URL) throws {
        let tmp = workDir.appendingPathComponent("mk-\(UUID().uuidString)")
        try HostPaths.makePrivateDir(tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        func openssl(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            p.arguments = args
            p.currentDirectoryURL = tmp
            p.environment = ["CWBR_P12": passphrase, "PATH": "/usr/bin:/bin"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw PairingError.openssl(p.terminationStatus) }
        }
        // named_curve: Security.framework can't read explicit EC parameters.
        try openssl(["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                     "-pkeyopt", "ec_param_enc:named_curve", "-nodes", "-keyout", "k.pem", "-out", "c.pem",
                     "-days", "3650", "-subj", "/CN=CWB Remote Mac host", "-sha256"])
        try openssl(["pkcs12", "-export", "-inkey", "k.pem", "-in", "c.pem", "-out", "id.p12",
                     "-passout", "env:CWBR_P12"])
        let data = try Data(contentsOf: tmp.appendingPathComponent("id.p12"))
        try writePrivate(data, to: p12)
    }

    static func importIdentity(_ p12: Data, passphrase: String) throws -> SecIdentity {
        var opts: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        if #available(macOS 15, *) { opts[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        let status = SecPKCS12Import(p12 as CFData, opts as CFDictionary, &items)
        guard status == errSecSuccess, let arr = items as? [[String: Any]], let first = arr.first,
              let id = first[kSecImportItemIdentity as String] else { throw PairingError.importFailed(status) }
        return id as! SecIdentity
    }

    /// DER SubjectPublicKeyInfo header of an uncompressed P-256 key.
    static let p256SpkiHeader = Data([
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ])

    static func pin(of identity: SecIdentity) -> Data? {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert,
              let pub = SecCertificateCopyKey(cert),
              let raw = SecKeyCopyExternalRepresentation(pub, nil) as Data?, raw.count == 65 else { return nil }
        return Data(SHA256.hash(data: p256SpkiHeader + raw))
    }

    // MARK: Auth

    public static let challengeVersion: UInt8 = 2

    /// [u8 2][32-byte nonce]
    static func challenge(nonce: Data) -> Data { Data([challengeVersion]) + nonce }

    /// The caps from a valid hello, or nil.
    static func verifyHello(_ payload: Data, key: Data, nonce: Data, pin: Data) -> UInt32? {
        guard payload.count >= 33, payload.u8(0) == challengeVersion else { return nil }
        let mac = payload.subdata(in: (payload.startIndex + 1)..<(payload.startIndex + 33))
        var message = Data("mrw2".utf8)
        message.append(nonce)
        message.append(pin)
        guard HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: SymmetricKey(data: key)) else {
            return nil
        }
        return payload.count >= 37 ? payload.u32(33) : 0
    }

    // MARK: Link and QR

    public func link(host: String, port: UInt16) -> String {
        "mrw2://\(host):\(port)?k=\(PairingStore.base32(key))&pin=\(pin.map { String(format: "%02x", $0) }.joined())&os=mac"
    }

    static func base32(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = ""
        var buffer = 0, bits = 0
        for b in data {
            buffer = (buffer << 8) | Int(b)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    /// Writes the pairing link as a QR PNG (0600). The link is never printed
    /// or logged; only this file holds it.
    public func writeQR(to url: URL, host: String, port: UInt16) throws {
        let text = link(host: host, port: port)
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { throw CocoaError(.featureUnsupported) }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let small = filter.outputImage else { throw CocoaError(.featureUnsupported) }
        let image = small.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let ctx = CIContext(options: [.useSoftwareRenderer: true])
        guard let cg = ctx.createCGImage(image, from: image.extent) else { throw CocoaError(.featureUnsupported) }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.featureUnsupported)
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        try PairingStore.writePrivate(data as Data, to: url)
        // Remember it so the host deletes it after the first phone pairs.
        try? PairingStore.writePrivate(Data(url.path.utf8), to: dir.appendingPathComponent("qr-path"))
    }

    /// After a phone authenticates: remove the QR file this host wrote, if
    /// it is still a plain file on the Desktop with the expected name.
    func removeWrittenQR() -> Bool {
        let marker = dir.appendingPathComponent("qr-path")
        guard let raw = try? Data(contentsOf: marker), let path = String(data: raw, encoding: .utf8) else { return false }
        try? FileManager.default.removeItem(at: marker)
        let url = URL(fileURLWithPath: path)
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop").path
        guard url.deletingLastPathComponent().path == desktop, url.lastPathComponent.hasPrefix("CWB-Remote"),
              url.pathExtension == "png",
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular else { return false }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// The name the phone should dial: the Mac's Tailscale MagicDNS name,
    /// else its Tailscale address, else its Bonjour name.
    public static func preferredHostName() -> String {
        let cli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        if FileManager.default.isExecutableFile(atPath: cli),
           let out = SystemCommand.run(cli, ["status", "--json"], timeout: 8)?.stdout,
           let json = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
           let me = json["Self"] as? [String: Any] {
            if let dns = me["DNSName"] as? String, !dns.isEmpty {
                return dns.hasSuffix(".") ? String(dns.dropLast()) : dns
            }
            if let ips = me["TailscaleIPs"] as? [String], let v4 = ips.first(where: { $0.contains(".") }) { return v4 }
        }
        if let local = SystemCommand.run("/usr/sbin/scutil", ["--get", "LocalHostName"], timeout: 5)?.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines), !local.isEmpty {
            return local + ".local"
        }
        return ProcessInfo.processInfo.hostName
    }
}
