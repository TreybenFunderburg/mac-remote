import SwiftUI
import UIKit

/// Pointer (trackpad: the finger moves the cursor) or Touch (the cursor
/// jumps under the finger). Chosen per device, never changed by rotation.
enum InputMode: String, CaseIterable, Identifiable {
    case pointer, touch
    var id: String { rawValue }
    var title: String { self == .pointer ? "Pointer" : "Touch" }
    var symbol: String { self == .pointer ? "cursorarrow.motionlines" : "hand.point.up.left" }
}

/// State of the Screen tab, shared by the SwiftUI chrome and the UIKit
/// remote surface.
@MainActor
final class ScreenModel: ObservableObject {
    @Published var inputMode: InputMode {
        didSet { UserDefaults.standard.set(inputMode.rawValue, forKey: Self.modeKey) }
    }
    /// Fit or Fill for the current orientation. A change made here (button,
    /// tray, two-finger double tap, Ctrl+Opt+Cmd+F) is remembered for this
    /// device class and orientation; `orientationChanged` loads the other one.
    @Published var fit: Viewport.Fit {
        didSet { if !loadingFit, fit != oldValue { fitPreference.save(fit, landscape: landscape) } }
    }
    /// The window is wider than tall (set by the Screen tab).
    private(set) var landscape = false
    private var orientationKnown = false
    private var loadingFit = false
    private let fitPreference: FitPreference
    /// 3-finger tap hides every floating control.
    @Published var chromeHidden = false
    @Published var keyboardUp = false
    /// The user opened the keyboard against the PC's focus state.
    @Published var keyboardPinned = false
    /// The key strip without the soft keyboard (or over a hardware keyboard).
    @Published var stripOnly = false
    @Published var stripPage = 0
    @Published private(set) var modifiers = ModifierState()
    @Published var trayOpen = false
    @Published var shelfOpen = false
    @Published var upright = false
    @Published var leftHeld = false
    @Published var rightHeld = false
    /// The visible part of the monitor (normalized), for the mini-map.
    @Published var visibleRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @Published var magnifierOpen = false
    @Published var hardwareKeyboard = false
    /// Bumped to ask the surface to reset zoom (e.g. after a display switch).
    @Published var resetToken = 0

    weak var client: RemoteClient?
    /// Taskbar shelf and loupe pictures come from here.
    var grabber: FrameGrabber?

    private static var modeKey: String { "inputMode.\(Pit.isPad ? "pad" : "phone")" }

    init(defaults: UserDefaults = .standard, pad: Bool = Pit.isPad) {
        let saved = UserDefaults.standard.string(forKey: Self.modeKey).flatMap(InputMode.init(rawValue:))
        // iPad defaults to Touch (a 1080p UI at 0.59x is tappable); the phone to Pointer.
        inputMode = saved ?? (pad ? .touch : .pointer)
        fitPreference = FitPreference(pad: pad, defaults: defaults)
        fit = fitPreference.fit(landscape: false)
    }

    /// The Screen tab's window changed shape: use the Fit / Fill choice saved
    /// for that orientation (or the device's default).
    func orientationChanged(landscape: Bool) {
        guard landscape != self.landscape || !orientationKnown else { return }
        orientationKnown = true
        self.landscape = landscape
        loadingFit = true
        fit = fitPreference.fit(landscape: landscape)
        loadingFit = false
    }

    // MARK: Keys

    /// Presses one key with the current modifiers, then clears one-shots.
    func press(_ code: UInt16, extra: UInt16 = 0) {
        client?.sendKey(keyCode: code, modifiers: modifiers.bits | extra)
        modifiers.consume()
    }

    /// Typed text from the soft keyboard. With a modifier active a typed
    /// character becomes a key event, so Ctrl then C sends Ctrl+C.
    func type(_ text: String) {
        for item in KeyMap.translate(text, modifiers: modifiers.bits) {
            switch item {
            case .text(let t): client?.sendText(t)
            case .key(let code, let mods): client?.sendKey(keyCode: code, modifiers: mods)
            }
        }
        if !text.isEmpty { modifiers.consume() }
    }

    func backspace() { press(KeyMap.backspace) }

    func tapModifier(_ m: WinModifier) {
        let before = modifiers.mode(m)
        apply(modifiers.tap(m, at: ProcessInfo.processInfo.systemUptime))
        if modifiers.mode(m) == .locked { Haptics.rigid() } else if before == .off { Haptics.selection() }
    }

    func holdModifier(_ m: WinModifier, _ down: Bool) {
        apply(down ? modifiers.holdBegan(m) : modifiers.holdEnded(m))
    }

    func releaseAll() {
        apply(modifiers.releaseAll())
        if leftHeld { client?.sendButtonAtCursor(.left, down: false); leftHeld = false }
        if rightHeld { client?.sendButtonAtCursor(.right, down: false); rightHeld = false }
    }

    private func apply(_ transitions: [ModifierState.Transition]) {
        for t in transitions {
            switch t {
            case .down(let m): client?.sendKeyEvent(down: true, keyCode: m.keyCode)
            case .up(let m): client?.sendKeyEvent(down: false, keyCode: m.keyCode)
            }
        }
    }

    /// Bits a hardware keyboard adds on top of its own (the strip's one-shots).
    var stripBits: UInt16 { modifiers.bits }
    func consumeOneShots() { modifiers.consume() }

    // MARK: Buttons

    /// The landscape L / R hold buttons: down while the finger is down.
    func holdButton(_ button: MouseButton, _ down: Bool) {
        if button == .left {
            guard leftHeld != down else { return }
            leftHeld = down
        } else {
            guard rightHeld != down else { return }
            rightHeld = down
        }
        client?.sendButtonAtCursor(button, down: down)
        if down { Haptics.medium() } else { Haptics.light() }
    }

    func rightClick() {
        client?.sendClickAtCursor(.right)
        Haptics.light()
    }

    func toggleKeyboard() {
        keyboardUp.toggle()
        keyboardPinned = keyboardUp && !(client?.textInputFocused ?? false)
        if keyboardUp { stripOnly = false }
    }

    /// Auto-raise: the keyboard follows the PC's text focus unless pinned.
    func focusChanged(_ focused: Bool) {
        guard !keyboardPinned, !hardwareKeyboard, keyboardUp != focused else { return }
        withAnimation(Motion.std) { keyboardUp = focused }
    }

    func toggleFit() {
        withAnimation(Motion.std) { fit = fit == .fill ? .fit : .fill }
        Haptics.selection()
    }

    // MARK: Windows shortcuts

    func ctrlAltDel() {
        // The service sends SAS; Windows ignores Ctrl+Alt+Del from SendInput.
        client?.sendSecureAttention()
    }

    /// Mac host: Command-Space and Control-Up (Mac keycodes, Mac bits).
    func spotlight() { client?.sendKey(keyCode: KeyMap.space, modifiers: 1) }
    func missionControl() { client?.sendKey(keyCode: KeyMap.up, modifiers: 8) }
    func taskView() { client?.sendKey(keyCode: WinKey.tab, modifiers: WinKey.winBit) }
    /// The machine on screen is a Mac: gestures use its shortcuts.
    var mac = false
    func showDesktop() {
        if mac { missionControl(); return }
        client?.sendKey(keyCode: WinKey.d, modifiers: WinKey.winBit)
    }
    func start() { client?.sendKey(keyCode: WinKey.windows, modifiers: 0) }
    /// Win+B focuses the taskbar's notification area.
    func trayIcons() { client?.sendKey(keyCode: 11, modifiers: WinKey.winBit) }
    func switchDesktop(next: Bool) {
        if mac {   // Control-arrow moves between Spaces.
            client?.sendKey(keyCode: next ? KeyMap.right : KeyMap.left, modifiers: 8)
            return
        }
        client?.sendKey(keyCode: next ? WinKey.right : WinKey.left, modifiers: WinKey.winBit | WinKey.ctrlBit)
    }
}
