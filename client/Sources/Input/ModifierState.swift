import Foundation

/// The Windows modifiers on the key strip. Bits and keycodes follow the wire
/// protocol: 8 Ctrl, 4 Alt, 2 Shift, 16 Win; keycodes are Mac virtual keys
/// (59 Ctrl, 58 Alt, 56 Shift, 0xF0 Win), mapped to VKs on the host.
enum WinModifier: CaseIterable, Hashable {
    case ctrl, alt, shift, win

    var bit: UInt16 {
        switch self {
        case .ctrl: return 8
        case .alt: return 4
        case .shift: return 2
        case .win: return 16
        }
    }

    var keyCode: UInt16 {
        switch self {
        case .ctrl: return 59
        case .alt: return 58
        case .shift: return 56
        case .win: return WinKey.windows
        }
    }

    var label: String {
        switch self {
        case .ctrl: return "ctrl"
        case .alt: return "alt"
        case .shift: return "shift"
        case .win: return "win"
        }
    }

    var spoken: String {
        switch self {
        case .ctrl: return "Control"
        case .alt: return "Alt"
        case .shift: return "Shift"
        case .win: return "Windows key"
        }
    }
}

/// One modifier state shared by the key strip, the soft keyboard and a
/// hardware keyboard (DESIGN.md section 8):
/// - tap = one-shot: applies to the next key, including a typed letter;
/// - double-tap = locked, until tapped again;
/// - press and hold = held, while the finger is down.
/// Locked and held modifiers send a real key-down to the PC (so Alt+Tab keeps
/// its switcher open); one-shot only sets bits on the next key.
struct ModifierState: Equatable {
    enum Mode: Equatable { case off, oneShot, locked, held }

    private(set) var modes: [WinModifier: Mode] = [:]
    private var lastTap: [WinModifier: TimeInterval] = [:]
    static let doubleTapWindow: TimeInterval = 0.35

    func mode(_ m: WinModifier) -> Mode { modes[m] ?? .off }

    /// Bits for the next key event.
    var bits: UInt16 {
        modes.reduce(0) { $1.value == .off ? $0 : $0 | $1.key.bit }
    }

    var isEmpty: Bool { bits == 0 }

    /// What the PC must be told after a change: a modifier key went down or up.
    enum Transition: Equatable { case down(WinModifier), up(WinModifier) }

    @discardableResult
    mutating func tap(_ m: WinModifier, at time: TimeInterval) -> [Transition] {
        let previous = mode(m)
        let isDouble = lastTap[m].map { time - $0 <= Self.doubleTapWindow } ?? false
        lastTap[m] = time
        switch previous {
        case .off:
            modes[m] = .oneShot
            return []
        case .oneShot:
            if isDouble {
                modes[m] = .locked
                return [.down(m)]
            }
            modes[m] = .off
            return []
        case .locked:
            modes[m] = .off
            lastTap[m] = nil
            return [.up(m)]
        case .held:
            return []
        }
    }

    mutating func holdBegan(_ m: WinModifier) -> [Transition] {
        guard mode(m) != .locked && mode(m) != .held else { return [] }
        modes[m] = .held
        return [.down(m)]
    }

    mutating func holdEnded(_ m: WinModifier) -> [Transition] {
        guard mode(m) == .held else { return [] }
        modes[m] = .off
        return [.up(m)]
    }

    /// Call after a key is sent: one-shots clear, locked and held stay.
    mutating func consume() {
        for (m, mode) in modes where mode == .oneShot { modes[m] = .off }
    }

    /// Everything off, for disconnects and leaving the Screen. Returns the
    /// key-ups the PC needs.
    mutating func releaseAll() -> [Transition] {
        let ups = modes.filter { $0.value == .locked || $0.value == .held }.map { Transition.up($0.key) }
        modes = [:]
        lastTap = [:]
        return ups
    }

    /// VoiceOver value: "one-shot" / "locked" / "held" / "off".
    func spokenState(_ m: WinModifier) -> String {
        switch mode(m) {
        case .off: return "off"
        case .oneShot: return "one-shot"
        case .locked: return "locked"
        case .held: return "held"
        }
    }
}
