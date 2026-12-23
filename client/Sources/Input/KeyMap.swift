import Foundation

/// Mac virtual keycodes (the wire format) for typed characters and hardware
/// keys. The host maps these to Windows virtual keys (PLAN section 1.4).
enum KeyMap {
    static let returnKey: UInt16 = 36, tab: UInt16 = 48, space: UInt16 = 49
    static let backspace: UInt16 = 51, escape: UInt16 = 53
    static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126

    /// US layout: character -> (keycode, needs Shift).
    private static let table: [Character: (UInt16, Bool)] = {
        var t: [Character: (UInt16, Bool)] = [:]
        let letters: [(Character, UInt16)] = [
            ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9),
            ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17), ("o", 31), ("u", 32),
            ("i", 34), ("p", 35), ("l", 37), ("j", 38), ("k", 40), ("n", 45), ("m", 46),
        ]
        for (c, k) in letters {
            t[c] = (k, false)
            t[Character(c.uppercased())] = (k, true)
        }
        let plain: [(Character, UInt16)] = [
            ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("6", 22), ("5", 23), ("=", 24), ("9", 25), ("7", 26),
            ("-", 27), ("8", 28), ("0", 29), ("]", 30), ("[", 33), ("'", 39), (";", 41), ("\\", 42), (",", 43),
            ("/", 44), (".", 47), ("`", 50), (" ", 49),
        ]
        for (c, k) in plain { t[c] = (k, false) }
        let shifted: [(Character, UInt16)] = [
            ("!", 18), ("@", 19), ("#", 20), ("$", 21), ("^", 22), ("%", 23), ("+", 24), ("(", 25), ("&", 26),
            ("_", 27), ("*", 28), (")", 29), ("}", 30), ("{", 33), ("\"", 39), (":", 41), ("|", 42), ("<", 43),
            ("?", 44), (">", 47), ("~", 50),
        ]
        for (c, k) in shifted { t[c] = (k, true) }
        return t
    }()

    static func key(for c: Character) -> (code: UInt16, shift: Bool)? {
        table[c].map { ($0.0, $0.1) }
    }

    /// What the soft keyboard sends for typed text while modifiers are active.
    /// With no modifier, text goes as `text` (Unicode, any language). With a
    /// modifier, a character that maps to a key becomes a key event with those
    /// modifiers, so Ctrl then C sends Ctrl+C instead of the letter c.
    enum Typed: Equatable {
        case text(String)
        case key(code: UInt16, modifiers: UInt16)
    }

    static func translate(_ text: String, modifiers: UInt16) -> [Typed] {
        if text == "\n" { return [.key(code: returnKey, modifiers: modifiers)] }
        guard modifiers != 0 else { return [.text(text)] }
        var out: [Typed] = []
        var pending = ""
        for c in text {
            if c == "\n" {
                if !pending.isEmpty { out.append(.text(pending)); pending = "" }
                out.append(.key(code: returnKey, modifiers: modifiers))
            } else if let k = key(for: c) {
                if !pending.isEmpty { out.append(.text(pending)); pending = "" }
                out.append(.key(code: k.code, modifiers: modifiers | (k.shift ? 2 : 0)))
            } else {
                pending.append(c)
            }
        }
        if !pending.isEmpty { out.append(.text(pending)) }
        return out
    }

    // MARK: Hardware keyboards (USB HID usage -> Mac keycode)

    static func macKeyCode(hidUsage u: Int) -> UInt16? {
        switch u {
        case 0x04...0x1D:
            let letters: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
            return letters[u - 0x04]
        case 0x1E...0x27:
            let digits: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]   // 1...9, 0
            return digits[u - 0x1E]
        case 0x28: return returnKey
        case 0x29: return escape
        case 0x2A: return backspace
        case 0x2B: return tab
        case 0x2C: return space
        case 0x2D: return 27   // -
        case 0x2E: return 24   // =
        case 0x2F: return 33   // [
        case 0x30: return 30   // ]
        case 0x31: return 42   // \
        case 0x33: return 41   // ;
        case 0x34: return 39   // '
        case 0x35: return 50   // `
        case 0x36: return 43   // ,
        case 0x37: return 47   // .
        case 0x38: return 44   // /
        case 0x3A...0x45: return WinKey.functionKeys[u - 0x3A]
        case 0x4A: return WinKey.home
        case 0x4B: return WinKey.pageUp
        case 0x4C: return WinKey.forwardDelete
        case 0x4D: return WinKey.end
        case 0x4E: return WinKey.pageDown
        case 0x4F: return right
        case 0x50: return left
        case 0x51: return down
        case 0x52: return up
        case 0x58: return returnKey   // keypad Enter
        default: return nil
        }
    }

    /// Modifier keys themselves: HID usage -> the Windows modifier it becomes.
    /// Cmd becomes Ctrl, so Cmd+C copies on the PC (the iPad habit).
    static func modifier(hidUsage u: Int) -> WinModifier? {
        switch u {
        case 0xE0, 0xE4, 0xE3, 0xE7: return .ctrl
        case 0xE1, 0xE5: return .shift
        case 0xE2, 0xE6: return .alt
        default: return nil
        }
    }
}
