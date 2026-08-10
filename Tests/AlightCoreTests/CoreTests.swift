import XCTest
@testable import AlightCore

final class HoverRaiseTests: XCTestCase {
    /// Baseline: pointer over an unfocused standard window, nothing special.
    func d(enabled: Bool = true, hover: CGWindowID? = 7, focused: CGWindowID? = 1,
           suppressed: CGWindowID? = nil, standard: Bool = true, ignored: Bool = false,
           button: Bool = false, typing: Bool = false,
           focusedTransient: Bool = false, sameApp: Bool = false) -> HoverDecision {
        decideHoverRaise(enabled: enabled, hoverWindowID: hover, focusedWindowID: focused,
                         suppressedWindowID: suppressed, isStandardWindow: standard,
                         isIgnoredApp: ignored, buttonDown: button, typingRecently: typing,
                         focusedIsTransient: focusedTransient, sameAppAsFocused: sameApp)
    }

    func testHoverOverUnfocusedWindowRaises() {
        XCTAssertEqual(d(), .raise)
    }

    func testDisabledIsOff() {
        XCTAssertEqual(d(enabled: false), .off)
    }

    func testDesktopAndDeadSpaceDoNothing() {
        XCTAssertEqual(d(hover: nil), .noWindow)
    }

    func testButtonDownBlocksEverything() {
        XCTAssertEqual(d(button: true), .dragging)
        XCTAssertEqual(d(hover: nil, button: true), .dragging)
    }

    func testTypingSuppresses() {
        XCTAssertEqual(d(typing: true), .typing)
    }

    func testMenusAndPopoversNeverRaise() {
        XCTAssertEqual(d(standard: false), .nonStandard)
    }

    func testIgnoredAppNeverRaises() {
        XCTAssertEqual(d(ignored: true), .ignoredApp)
    }

    func testAlreadyFocusedIsNoOp() {
        XCTAssertEqual(d(hover: 1, focused: 1), .sameWindow)
    }

    func testSuppressedWindowStaysInertUntilLeft() {
        // Cmd+Tab put window 7 under the pointer: twitching the mouse inside
        // it must NOT snap focus back...
        XCTAssertEqual(d(suppressed: 7), .suppressed)
        // ...but a DIFFERENT window under the pointer raises normally.
        XCTAssertEqual(d(hover: 9, suppressed: 7), .raise)
    }

    func testSameWindowWinsOverSuppression() {
        XCTAssertEqual(d(hover: 1, focused: 1, suppressed: 1), .sameWindow)
    }

    func testNoFocusedWindowStillRaises() {
        XCTAssertEqual(d(focused: nil), .raise)
    }

    // Browser extensions-bubble scenario: the bubble (transient subrole)
    // holds the app's focus; the pointer crosses the main window on its way
    // down into the bubble. Raising the main window steals key and the app
    // dismisses the bubble.
    func testHoveringTheParentWhileItsPopupHasFocusHandsOff() {
        XCTAssertEqual(d(hover: 332, focused: 51272,
                         focusedTransient: true, sameApp: true), .popupOpen)
    }

    func testAnotherAppStillRaisesWhileSomePopupHasFocus() {
        // FFM across apps is untouched: moving to a different app while a
        // popup is open is leaving the popup, same as clicking away.
        XCTAssertEqual(d(hover: 9, focused: 51272,
                         focusedTransient: true, sameApp: false), .raise)
    }

    func testStandardFocusInTheSameAppStillRaises() {
        // Two normal windows of one app: hovering the unfocused one raises it.
        XCTAssertEqual(d(hover: 7, focused: 1,
                         focusedTransient: false, sameApp: true), .raise)
    }

    func testThePopupItselfIsStillNonStandard() {
        XCTAssertEqual(d(hover: 51272, focused: 51272, standard: false,
                         focusedTransient: true, sameApp: true), .nonStandard)
    }
}

final class InputTrackerTests: XCTestCase {
    func testTypingRecency() {
        var it = InputTracker()
        it.keyDown(code: 4, cmd: false, at: 100)          // plain 'h'
        XCTAssertTrue(it.typingRecently(at: 100.9))
        XCTAssertFalse(it.typingRecently(at: 101.1))
    }

    func testClickIsAHandSwitch() {
        var it = InputTracker()
        it.click(at: 100)
        XCTAssertTrue(it.switchedByHand(at: 100.9))
        XCTAssertFalse(it.switchedByHand(at: 101.1))
    }

    func testCmdTabIsAHandSwitch() {
        var it = InputTracker()
        it.keyDown(code: 48, cmd: true, at: 100)          // Cmd+Tab
        XCTAssertTrue(it.switchedByHand(at: 101.0))
        XCTAssertFalse(it.switchedByHand(at: 102.0))
    }

    func testSpotlightIsAHandSwitch() {
        var it = InputTracker()
        it.keyDown(code: 49, cmd: true, at: 100)          // Cmd+Space
        XCTAssertTrue(it.switchedByHand(at: 105.0))
        XCTAssertFalse(it.switchedByHand(at: 107.0))
    }

    func testPlainTypingIsNotAHandSwitch() {
        var it = InputTracker()
        it.keyDown(code: 4, cmd: false, at: 100)
        XCTAssertFalse(it.switchedByHand(at: 100.1))
    }
}

final class SuppressionArmingTests: XCTestCase {
    func testBackgroundSelfActivationNeverSuppressesThePointerWindow() {
        // An app that grabs focus on its own -- a chat app finishing a
        // response, a notification -- must not make the window you are
        // pointing at unreachable until you move off it and back.
        XCTAssertFalse(shouldArmHoverSuppression(
            selfInduced: false, switchedByHand: false, spaceArrival: false))
    }

    func testPhysicalSwitchStillArmsIt() {
        XCTAssertTrue(shouldArmHoverSuppression(
            selfInduced: false, switchedByHand: true, spaceArrival: false))
    }

    func testOurOwnRaiseNeverArmsIt() {
        XCTAssertFalse(shouldArmHoverSuppression(
            selfInduced: true, switchedByHand: true, spaceArrival: false))
    }

    func testSpaceArrivalNeverArmsIt() {
        XCTAssertFalse(shouldArmHoverSuppression(
            selfInduced: false, switchedByHand: true, spaceArrival: true))
    }
}

final class ConfigTests: XCTestCase {
    func testRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("alight-test-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("config.json")
        var cfg = Config.defaults
        cfg.enabled = false
        cfg.delayMs = 150
        cfg.ignoreApps = ["com.example.app"]
        try cfg.save(to: url)
        XCTAssertEqual(Config.load(from: url), cfg)
        try? FileManager.default.removeItem(at: dir)
    }

    func testMissingFileFallsBackToDefaults() {
        let url = URL(fileURLWithPath: "/nonexistent/alight/config.json")
        XCTAssertEqual(Config.load(from: url), Config.defaults)
    }

    func testNegativeDelayClampsToZero() {
        let cfg = Config(enabled: true, delayMs: -50, ignoreApps: [])
        XCTAssertEqual(cfg.delay, 0)
    }
}
