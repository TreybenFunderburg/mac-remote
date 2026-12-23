import UIKit

/// App shortcuts on a hardware keyboard. They use Ctrl+Option+Cmd so they
/// never collide with Windows shortcuts (Pro design 7.2).
enum AppShortcut: String, CaseIterable {
    case keys = "k", monitor1 = "1", monitor2 = "2", monitor3 = "3"
    case sessions = "s", actions = "a", fitFill = "f", wall = "w"

    var title: String {
        switch self {
        case .keys: return "On-screen keys"
        case .monitor1: return "Monitor 1"
        case .monitor2: return "Monitor 2"
        case .monitor3: return "Monitor 3"
        case .sessions: return "Sessions"
        case .actions: return "Actions"
        case .fitFill: return "Fit or Fill"
        case .wall: return "Wall"
        }
    }

    static let flags: UIKeyModifierFlags = [.control, .alternate, .command]
}

/// Forwards every hardware key to the PC: Esc, arrows, Tab, F-keys and
/// Ctrl/Alt chords. Cmd becomes Ctrl (Cmd+C copies on the PC). A modifier
/// pressed on its own is sent as its own key down and up, so Alt held with
/// Tab presses works.
///
/// Ctrl, Option and Cmd are held back until another key comes: they may be
/// the start of an app shortcut (Ctrl+Option+Cmd+key), and a bare Alt that
/// reaches Windows opens the menu bar. If a shortcut fires, the held
/// modifiers are never sent; a modifier tapped alone is sent as a tap.
@MainActor
final class HardwareKeyRouter {
    var sendKey: (_ down: Bool, _ code: UInt16, _ mods: UInt16) -> Void = { _, _, _ in }
    /// Strip one-shots to add to the next key, and a hook to clear them.
    var extraBits: () -> UInt16 = { 0 }
    var consumeExtra: () -> Void = {}
    var onShortcut: (AppShortcut) -> Void = { _ in }
    /// Seen any hardware key: hide the soft key strip.
    var onHardwareKeyboard: () -> Void = {}

    private var downKeys: [Int: (code: UInt16, mods: UInt16)] = [:]
    /// Ctrl/Option/Cmd down but not sent yet, in press order.
    private var heldMods: [(usage: Int, code: UInt16)] = []
    /// Modifiers held during an app shortcut: their release sends nothing.
    private var swallowed: Set<Int> = []
    /// Two or more of Ctrl/Option/Cmd were held back together.
    private var chord = false

    /// HID usages of Ctrl, Option and Cmd, left and right (not Shift).
    static func isShortcutModifier(_ usage: Int) -> Bool {
        [0xE0, 0xE2, 0xE3, 0xE4, 0xE6, 0xE7].contains(usage)
    }

    private func flushHeld() {
        chord = false
        for m in heldMods {
            downKeys[m.usage] = (m.code, 0)
            sendKey(true, m.code, 0)
        }
        heldMods.removeAll()
    }

    static func bits(_ flags: UIKeyModifierFlags) -> UInt16 {
        var b: UInt16 = 0
        if flags.contains(.control) || flags.contains(.command) { b |= 8 }
        if flags.contains(.alternate) { b |= 4 }
        if flags.contains(.shift) { b |= 2 }
        return b
    }

    /// Returns the presses it did not handle (to pass to super).
    func began(_ presses: Set<UIPress>) -> Set<UIPress> {
        var rest = Set<UIPress>()
        for press in presses {
            guard let key = press.key else { rest.insert(press); continue }
            onHardwareKeyboard()
            if !keyDown(usage: key.keyCode.rawValue, flags: key.modifierFlags, chars: key.charactersIgnoringModifiers) {
                rest.insert(press)
            }
        }
        return rest
    }

    func ended(_ presses: Set<UIPress>) -> Set<UIPress> {
        var rest = Set<UIPress>()
        for press in presses {
            guard let key = press.key, keyUp(usage: key.keyCode.rawValue) else { rest.insert(press); continue }
        }
        return rest
    }

    /// One key down. False if it is not a key the PC gets.
    func keyDown(usage: Int, flags: UIKeyModifierFlags, chars: String) -> Bool {
        if let m = KeyMap.modifier(hidUsage: usage) {
            if Self.isShortcutModifier(usage) {
                heldMods.append((usage, m.keyCode))
                if heldMods.count > 1 { chord = true }
            } else {
                downKeys[usage] = (m.keyCode, 0)
                sendKey(true, m.keyCode, 0)
            }
            return true
        }
        if flags.isSuperset(of: AppShortcut.flags), let shortcut = AppShortcut(rawValue: chars.lowercased()) {
            // The held modifiers belong to the shortcut: never sent.
            for m in heldMods { swallowed.insert(m.usage) }
            heldMods.removeAll()
            onShortcut(shortcut)
            return true
        }
        guard let code = KeyMap.macKeyCode(hidUsage: usage) else { return false }
        flushHeld()
        let mods = Self.bits(flags) | extraBits()
        downKeys[usage] = (code, mods)
        sendKey(true, code, mods)
        return true
    }

    /// One key up. False if this router didn't take its press.
    func keyUp(usage: Int) -> Bool {
        if swallowed.remove(usage) != nil { return true }
        if let i = heldMods.firstIndex(where: { $0.usage == usage }) {
            let m = heldMods.remove(at: i)
            // A modifier tapped on its own goes to the PC as a tap. Two or
            // more held together and let go (an unfinished shortcut) send
            // nothing: a stray Alt tap would open the PC's menu bar.
            if !chord {
                sendKey(true, m.code, 0)
                sendKey(false, m.code, 0)
            }
            if heldMods.isEmpty { chord = false }
            return true
        }
        guard let down = downKeys.removeValue(forKey: usage) else { return false }
        sendKey(false, down.code, down.mods)
        if KeyMap.modifier(hidUsage: usage) == nil { consumeExtra() }
        return true
    }

    /// Focus lost: let go of everything still down.
    func releaseAll() {
        for (_, k) in downKeys { sendKey(false, k.code, k.mods) }
        downKeys.removeAll()
        heldMods.removeAll()
        swallowed.removeAll()
        chord = false
    }
}
