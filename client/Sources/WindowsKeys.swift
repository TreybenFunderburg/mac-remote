import SwiftUI
import UIKit

/// Keys and modifiers for a Windows host (hostInfo.os == "windows"), plan
/// section 2 "Per-OS input". Keycodes stay Mac virtual keycodes on the wire;
/// the host maps them to Windows virtual keys. Modifier bits: 1 Cmd, 2 Shift,
/// 4 Option, 8 Control, 16 Win (v2 only); the host turns Cmd and Control into
/// Ctrl and Option into Alt.
enum WinKey {
    static let windows: UInt16 = 0xF0          // v2-only keycode: the Windows key
    static let forwardDelete: UInt16 = 117
    static let home: UInt16 = 115, end: UInt16 = 119
    static let pageUp: UInt16 = 116, pageDown: UInt16 = 121
    static let tab: UInt16 = 48, d: UInt16 = 2
    static let left: UInt16 = 123, right: UInt16 = 124
    /// F1...F12 as Mac keycodes.
    static let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    /// Modifier bits and the keycode that holds each one down when latched.
    static let modifiers: [(label: String, bit: UInt16, keyCode: UInt16)] = [
        ("Ctrl", 8, 59), ("Alt", 4, 58), ("Shift", 2, 56), ("Win", 16, windows),
    ]
    static let winBit: UInt16 = 16, ctrlBit: UInt16 = 8
}

extension RemoteClient {
    var isWindowsHost: Bool { hostInfo?.os == "windows" }

    /// A single key transition, for latched modifiers (Alt held across Tabs).
    func sendKeyEvent(down: Bool, keyCode: UInt16, modifiers: UInt16 = 0) {
        sendRaw(.key, Data([down ? 1 : 0]) + Data.from(u16: keyCode) + Data.from(u16: modifiers))
    }

    /// Types the phone's clipboard text on the host. Uses the existing `text`
    /// message, so it works with any host.
    func sendPaste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        sendText(text)
    }

    /// Virtual-desktop and overview shortcuts for a swipe, per host OS.
    /// Windows: ←/→ Win+Ctrl+→/← (next/previous desktop), ↑ Win+Tab, ↓ Win+D.
    /// macOS: Control+arrows (Spaces, Mission Control, App Exposé).
    func sendSwipe(_ direction: TrackpadView.SwipeDirection) {
        if isWindowsHost {
            let winCtrl = WinKey.winBit | WinKey.ctrlBit
            switch direction {
            case .left: sendKey(keyCode: WinKey.right, modifiers: winCtrl)
            case .right: sendKey(keyCode: WinKey.left, modifiers: winCtrl)
            case .up: sendKey(keyCode: WinKey.tab, modifiers: WinKey.winBit)
            case .down: sendKey(keyCode: WinKey.d, modifiers: WinKey.winBit)
            }
        } else {
            let control: UInt16 = 8
            switch direction {
            case .left: sendKey(keyCode: MacKey.right.rawValue, modifiers: control)
            case .right: sendKey(keyCode: MacKey.left.rawValue, modifiers: control)
            case .up: sendKey(keyCode: MacKey.up.rawValue, modifiers: control)
            case .down: sendKey(keyCode: MacKey.down.rawValue, modifiers: control)
            }
        }
    }

    /// The laptop bar's chevrons: switch virtual desktop / Space.
    func sendDesktopSwitch(next: Bool) {
        sendSwipe(next ? .left : .right)
    }
}

/// The Windows modifier and key bar. Tap a modifier for a one-shot (applies to
/// the next key, like a physical keyboard); long-press to latch it, which
/// sends a real key-down and holds it until you tap it again (Alt+Tab with a
/// held Alt). The host releases everything if the connection drops.
struct WindowsKeyBar: View {
    @EnvironmentObject var client: RemoteClient
    @Binding var modifiers: UInt16
    @State private var latched: Set<UInt16> = []

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(WinKey.modifiers, id: \.bit) { m in
                    modifierButton(m.label, bit: m.bit, keyCode: m.keyCode)
                }
                Divider().frame(height: 22)
                key("⊞", WinKey.windows, mods: 0)
                key("esc", MacKey.escape.rawValue)
                key("tab", MacKey.tab.rawValue)
                key("←", MacKey.left.rawValue); key("↑", MacKey.up.rawValue)
                key("↓", MacKey.down.rawValue); key("→", MacKey.right.rawValue)
                key("Del", WinKey.forwardDelete)
                key("Home", WinKey.home); key("End", WinKey.end)
                key("PgUp", WinKey.pageUp); key("PgDn", WinKey.pageDown)
                Menu {
                    ForEach(Array(WinKey.functionKeys.enumerated()), id: \.offset) { i, code in
                        Button("F\(i + 1)") { press(code) }
                    }
                } label: { Text("F1–12").frame(minWidth: 44, minHeight: 44) }
                Menu {
                    Button { client.sendPaste() } label: {
                        Label("Type this device's clipboard", systemImage: "keyboard")
                    }
                    Button { client.requestHostClipboard() } label: {
                        Label("Copy the PC's clipboard here", systemImage: "arrow.down.doc")
                    }
                    Button { client.sendClipboardToHost() } label: {
                        Label("Put this clipboard on the PC", systemImage: "arrow.up.doc")
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Clipboard")
            }
            .padding(.horizontal, 12)
        }
        .font(.callout)
        .foregroundStyle(.white)
        .padding(.vertical, 2)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal, 8)
        .onDisappear { releaseLatched() }
    }

    private func modifierButton(_ label: String, bit: UInt16, keyCode: UInt16) -> some View {
        let isLatched = latched.contains(keyCode)
        let isOneShot = modifiers & bit != 0
        return Text(label)
            .frame(minWidth: 44, minHeight: 44)   // 44 pt touch target
            .background(isLatched ? Color.orange.opacity(0.85) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(isLatched ? Color.black : (isOneShot ? Color.orange : Color.white))
            .contentShape(Rectangle())
            .onTapGesture {
                if isLatched {
                    client.sendKeyEvent(down: false, keyCode: keyCode)
                    latched.remove(keyCode)
                } else {
                    modifiers ^= bit
                }
            }
            .onLongPressGesture(minimumDuration: 0.4) {
                guard !isLatched else { return }
                client.sendKeyEvent(down: true, keyCode: keyCode)
                latched.insert(keyCode)
                modifiers &= ~bit
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            }
            .accessibilityLabel("\(label)\(isLatched ? ", held" : "")")
            .accessibilityHint("Tap for the next key only. Long-press to hold it down.")
    }

    private func key(_ label: String, _ code: UInt16, mods: UInt16? = nil) -> some View {
        Button { press(code, mods: mods) } label: {
            Text(label).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
    }

    private func press(_ code: UInt16, mods: UInt16? = nil) {
        client.sendKey(keyCode: code, modifiers: mods ?? modifiers)
        // One-shot modifiers apply to one key, like a physical keyboard.
        modifiers = 0
    }

    private func releaseLatched() {
        for code in latched { client.sendKeyEvent(down: false, keyCode: code) }
        latched.removeAll()
    }
}
