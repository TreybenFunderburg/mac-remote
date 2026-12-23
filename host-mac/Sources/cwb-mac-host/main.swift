import AppKit
import CoreGraphics
import ApplicationServices
import CWBMacHostKit

// CWB Remote Host for macOS.
//
//   cwb-mac-host                         run (menu-bar app; the LaunchAgent starts this)
//   cwb-mac-host --write-pairing-qr P    write the pairing QR as a PNG at P (0600); prints nothing secret
//   cwb-mac-host --reset-pairing         new pairing key: every phone must pair again
//   cwb-mac-host --self-test             permissions, config and tools, one line each
//   --dry-actions                        log power/terminal actions instead of running them

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let paths = HostPaths.standard

// The LaunchAgent appends to host.log forever: start over past 5 MB.
let logFile = paths.logs.appendingPathComponent("host.log")
if let size = (try? FileManager.default.attributesOfItem(atPath: logFile.path))?[.size] as? Int, size > 5_000_000,
   let h = try? FileHandle(forWritingTo: logFile) {
    try? h.truncate(atOffset: 0)
    try? h.close()
}

func flag(_ name: String) -> Bool { args.contains(name) }
func value(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

if flag("--reset-pairing") {
    do {
        try PairingStore.resetKey(dir: paths.support)
        _ = try PairingStore(dir: paths.support)
        print("RESULT reset-pairing ok: write a new QR and pair the phone again")
        exit(0)
    } catch {
        print("RESULT reset-pairing FAILED: \(error)")
        exit(1)
    }
}

if let out = value("--write-pairing-qr") {
    let cfg = HostConfig.load(paths)
    do {
        let pairing = try PairingStore(dir: paths.support)
        let host = value("--host") ?? PairingStore.preferredHostName()
        try pairing.writeQR(to: URL(fileURLWithPath: (out as NSString).expandingTildeInPath), host: host, port: cfg.port)
        print("RESULT pairing QR written (the link is only in that file)")
        exit(0)
    } catch {
        print("RESULT pairing QR FAILED: \(error)")
        exit(1)
    }
}

if flag("--self-test") {
    let cfg = HostConfig.load(paths)
    print("screen recording: \(CGPreflightScreenCaptureAccess() ? "granted" : "NOT granted")")
    print("accessibility:    \(AXIsProcessTrusted() ? "granted" : "NOT granted")")
    print("port:             \(cfg.port)")
    print("max fps / idle:   \(cfg.maxFps) / \(cfg.idleFps) after \(Int(cfg.idleAfterSeconds)) s")
    do {
        _ = try PairingStore(dir: paths.support)
        print("pairing:          ready (key and TLS identity load)")
    } catch {
        print("pairing:          FAILED \(error)")
    }
    print("RESULT self-test done")
    exit(0)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var server: HostServer?
    var statusItem: NSStatusItem?
    var stateText = "Starting"
    var clientText = "No phone connected"
    let dry = flag("--dry-actions")

    func applicationDidFinishLaunching(_ n: Notification) {
        let cfg = HostConfig.load(paths)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem?.button?.image = NSImage(systemSymbolName: "iphone.radiowaves.left.and.right",
                                            accessibilityDescription: "CWB Remote Host")
        rebuildMenu()
        // The prompts appear once; after that these only report.
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        do {
            let pairing = try PairingStore(dir: paths.support)
            let s = HostServer(config: cfg, pairing: pairing, paths: paths, dryActions: dry)
            s.onState = { [weak self] st in
                DispatchQueue.main.async {
                    switch st {
                    case .starting: self?.stateText = "Starting"
                    case .listening(let port): self?.stateText = "Ready on port \(port)"; HostLog.info("listening on \(port)")
                    case .failed(let m): self?.stateText = "Needs attention: \(m)"; HostLog.info("listener: \(m)")
                    }
                    self?.rebuildMenu()
                }
            }
            s.onClients = { [weak self] video, controls in
                DispatchQueue.main.async {
                    var parts: [String] = []
                    if video != nil { parts.append("Phone viewing the screen") }
                    if controls > 0 { parts.append("\(controls) status link\(controls == 1 ? "" : "s")") }
                    self?.clientText = parts.isEmpty ? "No phone connected" : parts.joined(separator: " · ")
                    self?.rebuildMenu()
                }
            }
            s.start()
            server = s
            HostLog.info("CWB Remote Host started\(dry ? " (dry actions)" : "")")
        } catch {
            stateText = "Pairing files unusable: \(error)"
            HostLog.info(stateText)
            rebuildMenu()
        }
    }

    func rebuildMenu() {
        let menu = NSMenu()
        for line in ["CWB Remote Host", stateText, clientText] {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        if !CGPreflightScreenCaptureAccess() || !AXIsProcessTrusted() {
            menu.addItem(.separator())
            if !CGPreflightScreenCaptureAccess() {
                menu.addItem(item("Allow Screen Recording…", #selector(openScreenRecording)))
            }
            if !AXIsProcessTrusted() {
                menu.addItem(item("Allow Accessibility…", #selector(openAccessibility)))
            }
        }
        menu.addItem(.separator())
        menu.addItem(item("Put a pairing QR on the Desktop", #selector(writeQR)))
        statusItem?.menu = menu
    }

    func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc func openScreenRecording() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc func writeQR() {
        let cfg = HostConfig.load(paths)
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/CWB-Remote-Mac-pairing.png")
        DispatchQueue.global().async {
            do {
                let pairing = try PairingStore(dir: paths.support)
                try pairing.writeQR(to: url, host: PairingStore.preferredHostName(), port: cfg.port)
                HostLog.info("pairing QR written to the Desktop")
            } catch {
                HostLog.info("pairing QR failed: \(error)")
            }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
// The menu refreshes the permission lines every few seconds.
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in delegate.rebuildMenu() }
app.run()
