import XCTest
import UIKit
@testable import MacRemote

final class ModifierStateTests: XCTestCase {
    func testTapIsOneShotThenConsumed() {
        var m = ModifierState()
        XCTAssertEqual(m.tap(.ctrl, at: 0), [])
        XCTAssertEqual(m.mode(.ctrl), .oneShot)
        XCTAssertEqual(m.bits, 8)
        m.consume()
        XCTAssertEqual(m.mode(.ctrl), .off)
        XCTAssertEqual(m.bits, 0)
    }

    func testDoubleTapLocksAndHoldsTheKeyDown() {
        var m = ModifierState()
        _ = m.tap(.alt, at: 0)
        XCTAssertEqual(m.tap(.alt, at: 0.2), [.down(.alt)])
        XCTAssertEqual(m.mode(.alt), .locked)
        m.consume()
        XCTAssertEqual(m.mode(.alt), .locked, "a locked modifier survives a key press")
        XCTAssertEqual(m.tap(.alt, at: 2), [.up(.alt)])
        XCTAssertEqual(m.mode(.alt), .off)
    }

    func testSlowSecondTapTurnsOff() {
        var m = ModifierState()
        _ = m.tap(.shift, at: 0)
        _ = m.tap(.shift, at: 1)
        XCTAssertEqual(m.mode(.shift), .off)
    }

    func testHoldAndReleaseAll() {
        var m = ModifierState()
        XCTAssertEqual(m.holdBegan(.win), [.down(.win)])
        XCTAssertEqual(m.bits, 16)
        _ = m.tap(.ctrl, at: 0)
        _ = m.tap(.ctrl, at: 0.1)
        let ups = m.releaseAll()
        XCTAssertTrue(ups.contains(.up(.win)))
        XCTAssertTrue(ups.contains(.up(.ctrl)))
        XCTAssertEqual(m.bits, 0)
    }
}

final class KeyMapTests: XCTestCase {
    func testPlainTextStaysText() {
        XCTAssertEqual(KeyMap.translate("hi", modifiers: 0), [.text("hi")])
    }

    func testReturnBecomesTheEnterKey() {
        XCTAssertEqual(KeyMap.translate("\n", modifiers: 0), [.key(code: KeyMap.returnKey, modifiers: 0)])
    }

    /// P0: Ctrl then C on the soft keyboard must send Ctrl+C, not "c".
    func testCtrlPlusTypedLetterIsAKeyEvent() {
        XCTAssertEqual(KeyMap.translate("c", modifiers: 8), [.key(code: 8, modifiers: 8)])
    }

    func testAltPlusShiftedCharacterKeepsShift() {
        // "A" is the a key (0) with Shift; Alt+A arrives as mods Alt | Shift.
        XCTAssertEqual(KeyMap.translate("A", modifiers: 4), [.key(code: 0, modifiers: UInt16(4 | 2))])
    }

    func testHardwareUsagesMapToMacKeycodes() {
        XCTAssertEqual(KeyMap.macKeyCode(hidUsage: 0x04), 0)    // a
        XCTAssertEqual(KeyMap.macKeyCode(hidUsage: 0x06), 8)    // c
        XCTAssertEqual(KeyMap.macKeyCode(hidUsage: 0x29), KeyMap.escape)
        XCTAssertEqual(KeyMap.macKeyCode(hidUsage: 0x3A), 122)  // F1
        XCTAssertEqual(KeyMap.macKeyCode(hidUsage: 0x52), KeyMap.up)
        XCTAssertEqual(KeyMap.modifier(hidUsage: 0xE3), .ctrl)  // Cmd acts as Ctrl
        XCTAssertEqual(KeyMap.modifier(hidUsage: 0xE2), .alt)
    }

    @MainActor
    func testRouterBitsTurnCmdIntoCtrl() {
        XCTAssertEqual(HardwareKeyRouter.bits([.command]), 8)
        XCTAssertEqual(HardwareKeyRouter.bits([.control, .shift]), 10)
        XCTAssertEqual(HardwareKeyRouter.bits([.alternate]), 4)
    }

    func testAppShortcutsUseCtrlOptCmd() {
        XCTAssertEqual(AppShortcut.flags, [.control, .alternate, .command])
        XCTAssertEqual(AppShortcut(rawValue: "s"), .sessions)
    }
}

@MainActor
final class ShortcutLeakTests: XCTestCase {
    private func router() -> (HardwareKeyRouter, () -> [(Bool, UInt16)]) {
        let r = HardwareKeyRouter()
        var sent: [(Bool, UInt16)] = []
        r.sendKey = { down, code, _ in sent.append((down, code)) }
        return (r, { sent })
    }

    func testAppShortcutSendsNothingToThePC() {
        let (r, sent) = router()
        var fired: [AppShortcut] = []
        r.onShortcut = { fired.append($0) }
        let flags: UIKeyModifierFlags = [.control, .alternate, .command]
        for u in [0xE0, 0xE2, 0xE3] { _ = r.keyDown(usage: u, flags: [], chars: "") }
        _ = r.keyDown(usage: 0x0E, flags: flags, chars: "k")   // K
        _ = r.keyUp(usage: 0x0E)
        for u in [0xE3, 0xE2, 0xE0] { _ = r.keyUp(usage: u) }
        XCTAssertEqual(fired, [.keys])
        XCTAssertTrue(sent().isEmpty, "no bare Alt (or anything) reached the PC: \(sent())")
    }

    func testAbandonedChordSendsNothing() {
        let (r, sent) = router()
        _ = r.keyDown(usage: 0xE0, flags: [], chars: "")
        _ = r.keyDown(usage: 0xE2, flags: [], chars: "")
        _ = r.keyUp(usage: 0xE2)
        _ = r.keyUp(usage: 0xE0)
        XCTAssertTrue(sent().isEmpty)
    }

    func testAltTabStillWorksAndAltAloneIsATap() {
        let (r, sent) = router()
        _ = r.keyDown(usage: 0xE2, flags: [], chars: "")
        XCTAssertTrue(sent().isEmpty, "held back until the next key")
        _ = r.keyDown(usage: 0x2B, flags: [.alternate], chars: "\t")   // Tab
        XCTAssertEqual(sent().count, 2, "Alt down, then Tab down")
        XCTAssertTrue(sent()[0].0)
        _ = r.keyUp(usage: 0x2B)
        _ = r.keyUp(usage: 0xE2)
        XCTAssertEqual(sent().filter { !$0.0 }.count, 2, "both let go")

        let (r2, sent2) = router()
        _ = r2.keyDown(usage: 0xE2, flags: [], chars: "")
        _ = r2.keyUp(usage: 0xE2)
        XCTAssertEqual(sent2().map(\.0), [true, false], "a lone Alt tap still reaches the PC")
    }

    func testKeyboardPanIgnoresTheHomeInset() {
        // 932 pt screen, keyboard top at 596 (336 tall), 34 pt home inset.
        XCTAssertEqual(KeyboardHeight.overlap(screenMaxY: 932, keyboardMinY: 596, bottomInset: 34), 302)
        XCTAssertEqual(KeyboardHeight.overlap(screenMaxY: 932, keyboardMinY: 932, bottomInset: 34), 0)
    }
}
