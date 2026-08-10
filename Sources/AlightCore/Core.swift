// AlightCore: pure, testable decision logic for the alight daemon.
// No AppKit / AX here -- everything is deterministic so it can be unit-tested
// without a GUI session.

import Foundation
import CoreGraphics

// MARK: - Input tracker

/// The physical input that hover-raise has to reason about: typing (never
/// yank focus out from under it) and deliberate hand switches -- a click,
/// Cmd+Tab, or a Spotlight launch -- which are the only things allowed to
/// arm boundary-cross suppression.
public struct InputTracker {
    public private(set) var lastKey: TimeInterval = 0
    public private(set) var lastClick: TimeInterval = 0
    public private(set) var lastCmdTab: TimeInterval = 0
    public private(set) var lastCmdSpace: TimeInterval = 0

    public init() {}

    public mutating func click(at t: TimeInterval) { lastClick = t }

    public mutating func keyDown(code: Int64, cmd: Bool, at t: TimeInterval) {
        lastKey = t
        if cmd && code == 48 { lastCmdTab = t }            // Cmd+Tab switcher
        if cmd && code == 49 { lastCmdSpace = t }          // Cmd+Space Spotlight
    }

    public func typingRecently(at t: TimeInterval, guardWindow: TimeInterval = 1.0) -> Bool {
        return t - lastKey < guardWindow
    }

    /// Did the user just switch apps with their hands?
    public func switchedByHand(at t: TimeInterval) -> Bool {
        return t - lastClick < 1.0
            || t - lastCmdTab < 1.5
            || t - lastCmdSpace < 6.0
    }
}

/// Whether a focus change should arm boundary-cross suppression on the window
/// under the pointer (making it inert until the pointer leaves it).
///
/// ONLY a physical switch may arm it. Its whole purpose is "you switched by
/// keyboard or click, so a mouse twitch must not snap focus back" -- and an
/// app self-activating in the background is neither. Arming on those makes
/// every unsolicited activation a curse on whatever window the pointer
/// happens to rest on, which reads as a hover dead zone between two apps
/// that both grab focus on their own.
public func shouldArmHoverSuppression(
    selfInduced: Bool, switchedByHand: Bool, spaceArrival: Bool
) -> Bool {
    if selfInduced { return false }    // our own raise landing
    if spaceArrival { return false }   // the Space's front app auto-activating
    return switchedByHand
}

// MARK: - Hover-raise decision

public enum HoverDecision: String, Equatable {
    case off          // feature disabled
    case noWindow     // pointer over desktop / menu bar / Dock / dead space
    case dragging     // mouse button down -- never switch mid-drag
    case typing       // keystroke within the last second -- hands off
    case nonStandard  // menus, popovers, tooltips, sheets -- never raised
    case popupOpen    // a transient window holds this app's focus -- hands off its siblings
    case ignoredApp   // app the user excluded from hover-raise
    case suppressed   // window under pointer at last non-hover focus change
    case sameWindow   // already focused -- nothing to do
    case raise        // raise + focus the window under the pointer
}

/// The whole hover-raise policy in one pure function. `suppressedWindowID`
/// implements boundary-cross arming: after a click / Cmd+Tab / Spotlight /
/// programmatic focus change, the window sitting under the pointer stays
/// inert until the pointer leaves it -- so switching apps by keyboard and
/// then twitching the mouse never snaps focus back.
public func decideHoverRaise(
    enabled: Bool,
    hoverWindowID: CGWindowID?,
    focusedWindowID: CGWindowID?,
    suppressedWindowID: CGWindowID?,
    isStandardWindow: Bool,
    isIgnoredApp: Bool,
    buttonDown: Bool,
    typingRecently: Bool,
    focusedIsTransient: Bool = false,
    sameAppAsFocused: Bool = false
) -> HoverDecision {
    if !enabled { return .off }
    if buttonDown { return .dragging }
    guard let hover = hoverWindowID else { return .noWindow }
    if typingRecently { return .typing }
    if !isStandardWindow { return .nonStandard }
    if isIgnoredApp { return .ignoredApp }
    if let f = focusedWindowID, f == hover { return .sameWindow }
    // A transient window (extension bubble, dropdown, dialog) holds this
    // app's focus. Raising a sibling window steals key status and the app
    // dismisses the popup -- so a pointer crossing the parent on its way
    // INTO the popup would kill it. Hands off until the popup closes; this
    // is pure live state (no arming, no timers), so the instant focus
    // returns to a standard window, normal raising resumes. Other apps'
    // windows still raise: moving to another app is leaving the popup.
    if focusedIsTransient && sameAppAsFocused { return .popupOpen }
    if let s = suppressedWindowID, s == hover { return .suppressed }
    return .raise
}

// MARK: - Config and state

public struct Config: Codable, Equatable {
    public var enabled: Bool
    /// Settle delay in ms before a hovered window is raised. 0 = instant.
    public var delayMs: Double
    /// Bundle identifiers whose windows never hover-raise.
    public var ignoreApps: [String]

    public var delay: Double { max(0, delayMs) }

    public static let defaults = Config(enabled: true, delayMs: 0, ignoreApps: [])

    public init(enabled: Bool, delayMs: Double, ignoreApps: [String]) {
        self.enabled = enabled
        self.delayMs = delayMs
        self.ignoreApps = ignoreApps
    }

    public static func load(from url: URL) -> Config {
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(Config.self, from: data)
        else { return .defaults }
        return cfg
    }

    public func save(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

public struct DaemonState: Codable {
    public var pid: Int32
    public var updatedAt: TimeInterval
    public var axTrusted: Bool
    public var tapAlive: Bool
    public var enabled: Bool
    public var raiseCount: Int
    public var lastRaise: String

    public init(pid: Int32, updatedAt: TimeInterval, axTrusted: Bool,
                tapAlive: Bool, enabled: Bool, raiseCount: Int, lastRaise: String) {
        self.pid = pid
        self.updatedAt = updatedAt
        self.axTrusted = axTrusted
        self.tapAlive = tapAlive
        self.enabled = enabled
        self.raiseCount = raiseCount
        self.lastRaise = lastRaise
    }

    public static func load(from url: URL) -> DaemonState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DaemonState.self, from: data)
    }

    public func save(to url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? enc.encode(self).write(to: url, options: .atomic)
    }
}
