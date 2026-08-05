import XCTest
@testable import AlightCore

final class HoverRaiseTests: XCTestCase {
    /// Baseline: pointer over an unfocused standard window, nothing special.
    func d(enabled: Bool = true, hover: CGWindowID? = 7, focused: CGWindowID? = 1,
           suppressed: CGWindowID? = nil, standard: Bool = true, ignored: Bool = false,
           button: Bool = false, typing: Bool = false) -> HoverDecision {
        decideHoverRaise(enabled: enabled, hoverWindowID: hover, focusedWindowID: focused,
                         suppressedWindowID: suppressed, isStandardWindow: standard,
                         isIgnoredApp: ignored, buttonDown: button, typingRecently: typing)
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
}

final class TypingTrackerTests: XCTestCase {
    func testTypingRecency() {
        var tt = TypingTracker()
        tt.keyDown(at: 100)
        XCTAssertTrue(tt.typingRecently(at: 100.9))
        XCTAssertFalse(tt.typingRecently(at: 101.1))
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
