import AppKit
import ApplicationServices
import CoreGraphics

@main
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var server: Server!
    private var currentState: Server.State = .idle

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)   // menubar only, no Dock icon
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(
            systemSymbolName: "display.and.arrow.down",
            accessibilityDescription: "MacRemote")

        server = Server(token: Self.loadOrCreateToken())
        server.onState = { [weak self] state in
            DispatchQueue.main.async {
                self?.currentState = state
                self?.rebuildMenu()
            }
        }

        rebuildMenu()
        requestPermissionsThenStart()
    }

    // MARK: - Permissions

    /// Both of these show a system dialog on first call and cannot be approved
    /// programmatically — SIP protects the TCC database. One-time, on this Mac.
    private func requestPermissionsThenStart() {
        let screenOK = CGPreflightScreenCaptureAccess()
        if !screenOK {
            CGRequestScreenCaptureAccess()
        }

        let axOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        let axOK = AXIsProcessTrustedWithOptions(axOptions as CFDictionary)

        if screenOK && axOK {
            server.start()
        } else {
            currentState = .failed("Waiting for permissions")
            rebuildMenu()
            // Poll until the user grants both, then come up automatically.
            Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                guard CGPreflightScreenCaptureAccess(),
                      AXIsProcessTrusted() else { return }
                t.invalidate()
                self.server.start()
            }
        }
    }

    // MARK: - Menu

    private func rebuildMenu() {
        let menu = NSMenu()

        let (statusText, detail) = describeState()
        let header = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if let detail {
            let d = NSMenuItem(title: detail, action: nil, keyEquivalent: "")
            d.isEnabled = false
            menu.addItem(d)
        }

        menu.addItem(.separator())

        let ipItem = NSMenuItem(title: "Address:  \(Self.lanAddress()):\(defaultPort)",
                                action: #selector(copyAddress), keyEquivalent: "")
        ipItem.target = self
        menu.addItem(ipItem)

        let tokenItem = NSMenuItem(title: "Pairing code:  \(server.token)",
                                   action: #selector(copyToken), keyEquivalent: "")
        tokenItem.target = self
        menu.addItem(tokenItem)

        menu.addItem(.separator())

        if case .failed = currentState {
            let fix = NSMenuItem(title: "Open Privacy Settings…",
                                 action: #selector(openPrivacySettings), keyEquivalent: "")
            fix.target = self
            menu.addItem(fix)
        }

        let restart = NSMenuItem(title: "Restart Server",
                                 action: #selector(restartServer), keyEquivalent: "r")
        restart.target = self
        menu.addItem(restart)

        let quit = NSMenuItem(title: "Quit MacRemote Host",
                              action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    private func describeState() -> (String, String?) {
        switch currentState {
        case .idle:                return ("MacRemote — stopped", nil)
        case .listening:           return ("MacRemote — waiting for iPhone", nil)
        case .connected(let who):  return ("MacRemote — connected", "Client: \(who)")
        case .failed(let msg):     return ("MacRemote — needs attention", msg)
        }
    }

    // MARK: - Actions

    @objc private func copyAddress() {
        let s = "\(Self.lanAddress()):\(defaultPort)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    @objc private func copyToken() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(server.token, forType: .string)
    }

    @objc private func openPrivacySettings() {
        let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }

    @objc private func restartServer() {
        server.stop()
        requestPermissionsThenStart()
    }

    @objc private func quit() {
        server.stop()
        NSApp.terminate(nil)
    }

    // MARK: - Helpers

    private static func loadOrCreateToken() -> String {
        let key = "MacRemotePairingToken"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        // Unambiguous alphabet — no O/0/I/1 — since this gets typed on a phone.
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let chars = bytes.map { alphabet[Int($0) % alphabet.count] }
        let token = String(chars[0..<4]) + "-" + String(chars[4..<8])
        UserDefaults.standard.set(token, forKey: key)
        return token
    }

    private static func lanAddress() -> String {
        var address = "unavailable"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return address }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard ptr.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(ptr.pointee.ifa_addr,
                           socklen_t(ptr.pointee.ifa_addr.pointee.sa_len),
                           &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                address = String(cString: host)
                break
            }
        }
        return address
    }
}
