// alight: focus follows your pointer. Invisibly.
//
// Not an app -- no icon, no window, no menu bar item, no notifications.
// A LaunchAgent runs `alight daemon` 24/7 from login:
//   - The window under the pointer takes focus instantly (or after a
//     configurable settle delay).
//   - Fully event-driven: an idle mouse costs zero CPU. No polling, ever.
//   - Never fires while you type or drag. Menus, popovers and tooltips are
//     never raised. After a click / Cmd+Tab / Spotlight switch, the window
//     under the pointer stays inert until the pointer leaves it -- keyboard
//     switching plus a mouse twitch never snaps focus back.
//
//   alight status | on | off | delay <ms>
//   alight ignore list|add <bundle-id>|remove <bundle-id>
//   alight install | uninstall | log [n]

import AppKit
import ApplicationServices
import AlightCore

// MARK: - Paths

let home = FileManager.default.homeDirectoryForCurrentUser
let configDir = home.appendingPathComponent(".config/alight")
let configURL = configDir.appendingPathComponent("config.json")
let stateURL = configDir.appendingPathComponent("state.json")
let logURL = home.appendingPathComponent("Library/Logs/alight.log")
let binURL = home.appendingPathComponent(".local/bin/alight")
let plistURL = home.appendingPathComponent("Library/LaunchAgents/com.alight.daemon.plist")
let launchLabel = "com.alight.daemon"
let signIdentifier = "com.alight.daemon"

func log(_ msg: String) {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "\(df.string(from: Date())) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: logURL)
    }
}

// MARK: - AX helpers

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

func axFocusedWindow(ofPid pid: pid_t) -> AXUIElement? {
    let appEl = AXUIElementCreateApplication(pid)
    var ref: CFTypeRef?
    for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
        if AXUIElementCopyAttributeValue(appEl, attr as CFString, &ref) == .success,
           let ref { return (ref as! AXUIElement) }
    }
    return nil
}

func axIsStandardWindow(_ w: AXUIElement) -> Bool {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &ref) == .success,
          let s = ref as? String else { return false }
    return s == kAXStandardWindowSubrole as String
}

func axFrame(_ w: AXUIElement) -> CGRect? {
    var posRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &posRef) == .success,
          AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef) == .success,
          let posRef, let sizeRef else { return nil }
    var p = CGPoint.zero
    var s = CGSize.zero
    guard AXValueGetValue(posRef as! AXValue, .cgPoint, &p),
          AXValueGetValue(sizeRef as! AXValue, .cgSize, &s) else { return nil }
    return CGRect(origin: p, size: s)
}

func axWindowID(_ w: AXUIElement) -> CGWindowID? {
    var wid: CGWindowID = 0
    return _AXUIElementGetWindow(w, &wid) == .success ? wid : nil
}

func axPid(_ w: AXUIElement) -> pid_t? {
    var p: pid_t = 0
    return AXUIElementGetPid(w, &p) == .success ? p : nil
}

/// Bring an app to front. AX frontmost is primary (not subject to macOS
/// cooperative-activation rules); NSRunningApplication.activate is backup.
func bringToFront(_ app: NSRunningApplication) {
    let el = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetAttributeValue(el, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    if #available(macOS 14.0, *) {
        app.activate()
    } else {
        app.activate(options: [])
    }
}

// MARK: - Daemon

final class Daemon {
    var config = Config.load(from: configURL)
    var input = InputTracker()
    var tap: CFMachPort?
    var configMtime: Date?
    var promptedForAX = false

    var buttonDown = false
    /// Frame of the last hover target -- pointer moves inside it are a pure
    /// bounds check, no AX calls. Cleared whenever focus changes under us.
    var hoverFrame: CGRect?
    /// Boundary-cross arming: the window under the pointer at the last
    /// non-hover focus change stays inert until the pointer leaves it.
    var suppressedWindowID: CGWindowID?
    var lastHitTest: TimeInterval = 0
    var raiseCount = 0
    var lastRaise = "(none yet)"
    /// Pid of our own in-flight raise so the activation observer knows it.
    /// Armed BEFORE the AX calls (Electron apps self-activate off the raise
    /// alone); expires after 1s so a raise that never lands can't mask a
    /// later real activation.
    var hoverRaisePid: pid_t?
    var hoverRaiseAt: TimeInterval = 0
    /// Space navigation auto-activates the target Space's front app; that
    /// activation must not suppress the window under the pointer.
    var lastSpaceChange: TimeInterval = 0
    var pendingHitTest: DispatchWorkItem?
    var pendingRaise: DispatchWorkItem?
    var pendingRaiseTarget: CGWindowID?
    lazy var systemWide = AXUIElementCreateSystemWide()

    var axReady: Bool { AXIsProcessTrusted() && tap != nil }

    func start() {
        // Focus changes are user-interactive work: keep the raise path on
        // the highest scheduling tier so it never queues behind housekeeping.
        Thread.current.qualityOfService = .userInteractive
        // A bare CLI process never receives activeSpaceDidChange -- that
        // notification needs a window-server connection. Prohibited policy
        // keeps the connection invisible: no Dock icon, no Cmd+Tab entry.
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication else { return }
            self?.handleActivation(app)
        }
        // Switching Spaces (swipe / Ctrl+arrow / Mission Control) makes macOS
        // auto-activate that Space's front app. Without this, that activation
        // suppresses the window under the pointer on every arrival, so
        // hover-raise feels dead right after switching Spaces.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.lastSpaceChange = Date().timeIntervalSince1970
            self.hoverFrame = nil        // cached frame belongs to the old Space
            self.cancelPendingRaise()
        }
        tryStartTap()
        if !AXIsProcessTrusted() && !promptedForAX {
            // One prompt per daemon start: registers "alight" in the
            // Accessibility pane so granting is a single toggle.
            promptedForAX = true
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            if self?.tap == nil { self?.tryStartTap() }
        }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.reloadConfigIfChanged()
        }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.writeState()
            self?.hoverFrame = nil   // window frames drift; re-derive cheaply
            self?.rotateLogIfNeeded()
        }
        writeState()
        log("daemon started (pid \(ProcessInfo.processInfo.processIdentifier), axTrusted=\(AXIsProcessTrusted()))")
    }

    func tryStartTap() {
        guard AXIsProcessTrusted() else { return }
        func bit(_ t: CGEventType) -> CGEventMask { 1 << CGEventMask(t.rawValue) }
        let mask = bit(.mouseMoved) | bit(.leftMouseDown) | bit(.leftMouseUp) | bit(.keyDown)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                if let refcon {
                    Unmanaged<Daemon>.fromOpaque(refcon).takeUnretainedValue()
                        .handleTap(type: type, event: event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            log("event tap creation failed (permission missing?)")
            return
        }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        log("event tap live -- hover-raise armed")
        writeState()
    }

    func handleTap(type: CGEventType, event: CGEvent) {
        let t = Date().timeIntervalSince1970
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .mouseMoved:
            handleMouseMoved(event.location, at: t)
        case .leftMouseDown:
            buttonDown = true
            input.click(at: t)
            cancelPendingRaise()
        case .leftMouseUp:
            buttonDown = false
            hoverFrame = nil   // a drag may have moved the window under us
        case .keyDown:
            input.keyDown(code: event.getIntegerValueField(.keyboardEventKeycode),
                          cmd: event.flags.contains(.maskCommand), at: t)
            cancelPendingRaise()   // typing kills any settle-raise in flight
        default:
            break
        }
    }

    // MARK: hover-raise engine

    /// Window under a screen point, via AX hit-test.
    func axWindowAtPosition(_ p: CGPoint) -> (AXUIElement?, CGWindowID?, Bool) {
        var elRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(p.x), Float(p.y), &elRef) == .success,
              let el = elRef else { return (nil, nil, false) }
        var win: AXUIElement?
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &winRef) == .success,
           let winRef {
            win = (winRef as! AXUIElement)
        } else {
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
               (roleRef as? String) == kAXWindowRole as String {
                win = el
            }
        }
        guard let w = win else { return (nil, nil, false) }
        return (w, axWindowID(w), axIsStandardWindow(w))
    }

    /// Every mouseMoved lands here. The hot path is a single rect-contains;
    /// hit-tests are throttled to one display frame (16ms) with a trailing
    /// edge so the final resting position is always evaluated. Idle mouse =
    /// zero work.
    func handleMouseMoved(_ p: CGPoint, at t: TimeInterval) {
        guard config.enabled, axReady, !buttonDown else { return }
        if let hf = hoverFrame, hf.contains(p) { return }
        pendingHitTest?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.evaluateHover(at: p) }
        pendingHitTest = item
        let wait = max(0, 0.016 - (t - lastHitTest))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    func evaluateHover(at p: CGPoint) {
        lastHitTest = Date().timeIntervalSince1970
        let (winEl, hoverID, standard) = axWindowAtPosition(p)

        // Pointer has left the suppressed window -> re-arm hover for it.
        if let s = suppressedWindowID, hoverID != s { suppressedWindowID = nil }

        var focusedID: CGWindowID?
        var focusedIsTransient = false
        var sameAppAsFocused = false
        if let front = NSWorkspace.shared.frontmostApplication,
           let fw = axFocusedWindow(ofPid: front.processIdentifier) {
            focusedID = axWindowID(fw)
            focusedIsTransient = !axIsStandardWindow(fw)
            if let w = winEl, let hoverPid = axPid(w) {
                sameAppAsFocused = hoverPid == front.processIdentifier
            }
        }
        var ignored = false
        if !config.ignoreApps.isEmpty, let w = winEl, let pid = axPid(w),
           let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier {
            ignored = config.ignoreApps.contains(bundle)
        }
        let decision = decideHoverRaise(
            enabled: config.enabled,
            hoverWindowID: hoverID,
            focusedWindowID: focusedID,
            suppressedWindowID: suppressedWindowID,
            isStandardWindow: standard,
            isIgnoredApp: ignored,
            buttonDown: buttonDown,
            typingRecently: input.typingRecently(at: lastHitTest),
            focusedIsTransient: focusedIsTransient,
            sameAppAsFocused: sameAppAsFocused
        )

        // A pending settle-raise only survives while the pointer stays on
        // its target.
        if pendingRaiseTarget != nil && pendingRaiseTarget != hoverID {
            cancelPendingRaise()
        }

        switch decision {
        case .raise:
            guard let w = winEl, let wid = hoverID else { return }
            let delay = config.delay / 1000.0
            if delay <= 0 {
                executeRaise(w)
            } else if pendingRaiseTarget != wid {
                let item = DispatchWorkItem { [weak self] in
                    self?.pendingRaise = nil
                    self?.pendingRaiseTarget = nil
                    self?.executeRaise(w)
                }
                pendingRaise = item
                pendingRaiseTarget = wid
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
        case .sameWindow, .suppressed:
            // Cache the frame so staying inside it is a pure bounds check.
            if let w = winEl { hoverFrame = axFrame(w) }
        default:
            // typing / nonStandard / ignoredApp / noWindow: no frame cache --
            // these must be re-evaluated as soon as conditions change.
            break
        }
    }

    func executeRaise(_ w: AXUIElement) {
        guard let pid = axPid(w),
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        // Arm BEFORE any AX call: Electron apps self-activate off the raise
        // or main-window change alone. If that activation arrives unarmed,
        // the observer suppresses the very window being hover-raised.
        hoverRaisePid = pid
        hoverRaiseAt = Date().timeIntervalSince1970
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            bringToFront(app)
        }
        raiseCount += 1
        hoverFrame = axFrame(w)
        suppressedWindowID = nil
        lastRaise = app.localizedName ?? "?"
    }

    func cancelPendingRaise() {
        pendingRaise?.cancel()
        pendingRaise = nil
        pendingRaiseTarget = nil
    }

    /// A focus change the user made BY HAND boundary-arms the window under
    /// the pointer: it stays inert until the pointer leaves it, so switching
    /// by keyboard and then twitching the mouse never snaps focus back. An
    /// app that grabs focus on its own gets no such veto -- otherwise two
    /// self-activating apps make each other unreachable by hover.
    func handleActivation(_ app: NSRunningApplication) {
        let now = Date().timeIntervalSince1970
        if now - hoverRaiseAt >= 1.0 { hoverRaisePid = nil }   // stale arm
        let selfInduced = app.processIdentifier == hoverRaisePid
        if selfInduced {
            hoverRaisePid = nil
            return
        }
        cancelPendingRaise()
        hoverFrame = nil
        guard config.enabled, axReady,
              shouldArmHoverSuppression(selfInduced: selfInduced,
                                        switchedByHand: input.switchedByHand(at: now),
                                        spaceArrival: now - lastSpaceChange < 2.0),
              let loc = CGEvent(source: nil)?.location
        else { return }
        suppressedWindowID = axWindowAtPosition(loc).1
    }

    // MARK: config + state

    func reloadConfigIfChanged() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: configURL.path),
              let mtime = attrs[.modificationDate] as? Date else { return }
        // First tick must diff-check too: a config write between our init
        // load and this baseline would otherwise be silently absorbed.
        if mtime != configMtime {
            configMtime = mtime
            let fresh = Config.load(from: configURL)
            if fresh != config {
                config = fresh
                log("config reloaded: enabled=\(config.enabled) delayMs=\(Int(config.delayMs))")
                writeState()
            }
        }
    }

    /// Cap the 24/7 log at 5MB by truncating IN PLACE to the last ~1MB.
    /// In place (not atomic-replace) so launchd's stdout/stderr descriptor
    /// keeps pointing at the live inode.
    func rotateLogIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = (attrs[.size] as? NSNumber)?.intValue, size > 5_000_000,
              let data = try? Data(contentsOf: logURL) else { return }
        var tail = data.suffix(1_000_000)
        if let nl = tail.firstIndex(of: 0x0A) { tail = tail[tail.index(after: nl)...] }
        if let h = try? FileHandle(forWritingTo: logURL) {
            try? h.truncate(atOffset: 0)
            h.write(Data(tail))
            try? h.close()
            log("log rotated (was \(size / 1_000_000)MB, kept last ~1MB)")
        }
    }

    func writeState() {
        DaemonState(
            pid: ProcessInfo.processInfo.processIdentifier,
            updatedAt: Date().timeIntervalSince1970,
            axTrusted: AXIsProcessTrusted(),
            tapAlive: tap != nil,
            enabled: config.enabled,
            raiseCount: raiseCount,
            lastRaise: lastRaise
        ).save(to: stateURL)
    }
}

// MARK: - CLI commands

func mutateConfig(_ change: (inout Config) -> Void) {
    var cfg = Config.load(from: configURL)
    change(&cfg)
    do { try cfg.save(to: configURL) } catch {
        print("failed to write config: \(error)")
        exit(1)
    }
}

func cmdStatus() {
    let cfg = Config.load(from: configURL)
    let state = DaemonState.load(from: stateURL)
    let fresh = state.map { Date().timeIntervalSince1970 - $0.updatedAt < 15 } ?? false
    let installed = FileManager.default.fileExists(atPath: plistURL.path)

    let tty = isatty(1) == 1
    let B = tty ? "\u{1B}[1m" : ""     // bold
    let D = tty ? "\u{1B}[2m" : ""     // dim
    let G = tty ? "\u{1B}[32m" : ""    // green
    let R = tty ? "\u{1B}[31m" : ""    // red
    let X = tty ? "\u{1B}[0m" : ""     // reset
    func dot(_ good: Bool) -> String { "\(good ? G : R)●\(X)" }

    print("")
    print("  \(B)alight\(X) \(D)— focus follows your pointer, invisibly\(X)")
    print("")
    if let s = state, fresh {
        let perm = s.axTrusted && s.tapAlive
        let mode = cfg.delay > 0 ? "settle \(Int(cfg.delay))ms" : "instant"
        print("  \(dot(true)) daemon      running \(D)(pid \(s.pid))\(X)")
        if perm {
            print("  \(dot(true)) permission  granted")
        } else {
            print("  \(dot(false)) permission  \(R)missing\(X)")
            print("    \(D)System Settings → Privacy & Security → Accessibility → enable alight\(X)")
        }
        print("  \(dot(s.enabled && perm)) hover       \(s.enabled ? "on \(D)· \(mode)\(X)" : "off")")
        print("    \(D)session     \(s.raiseCount) raises · last: \(s.lastRaise)\(X)")
    } else if installed {
        print("  \(dot(false)) daemon      \(R)not responding\(X) \(D)(installed — check: alight log)\(X)")
    } else {
        print("  \(dot(false)) daemon      not installed \(D)— run: alight install\(X)")
        print("  \(dot(cfg.enabled)) hover       \(cfg.enabled ? "on" : "off") \(D)(config)\(X)")
    }
    if !cfg.ignoreApps.isEmpty {
        print("    \(D)ignoring    \(cfg.ignoreApps.joined(separator: ", "))\(X)")
    }
    print("")
}

func cmdInstall() {
    let fm = FileManager.default
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()

    try? fm.createDirectory(at: binURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? fm.createDirectory(at: configDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    if selfPath != binURL.resolvingSymlinksInPath() {
        try? fm.removeItem(at: binURL)   // fresh inode: cp-over-existing trips
        do { try fm.copyItem(at: selfPath, to: binURL) } catch {   // the kernel's signature cache (SIGKILL)
            print("failed to install binary: \(error)")
            exit(1)
        }
    }
    // Re-sign with a STABLE identifier and an identifier-only designated
    // requirement. SwiftPM's default ad-hoc identifier embeds a per-build
    // hash, so every rebuild would look like a brand-new binary to TCC and
    // silently orphan the Accessibility grant. With this requirement the
    // grant survives updates (as long as install is done through this
    // command).
    let cs = Process()
    cs.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    cs.arguments = ["-f", "-s", "-", "-i", signIdentifier,
                    "-r=designated => identifier \"\(signIdentifier)\"",
                    binURL.path]
    try? cs.run()
    cs.waitUntilExit()
    if cs.terminationStatus != 0 {
        print("warning: codesign re-sign failed (status \(cs.terminationStatus))")
    }
    if !fm.fileExists(atPath: configURL.path) {
        try? Config.defaults.save(to: configURL)
    }

    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key><string>\(launchLabel)</string>
        <key>ProgramArguments</key>
        <array>
            <string>\(binURL.path)</string>
            <string>daemon</string>
        </array>
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><true/>
        <key>ProcessType</key><string>Interactive</string>
        <key>StandardOutPath</key><string>\(logURL.path)</string>
        <key>StandardErrorPath</key><string>\(logURL.path)</string>
    </dict>
    </plist>
    """
    do { try plist.write(to: plistURL, atomically: true, encoding: .utf8) } catch {
        print("failed to write LaunchAgent plist: \(error)")
        exit(1)
    }

    let uid = getuid()
    func launchctl(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }
    launchctl(["bootout", "gui/\(uid)/\(launchLabel)"])
    Thread.sleep(forTimeInterval: 0.5)
    launchctl(["bootstrap", "gui/\(uid)", plistURL.path])

    // Trigger the Accessibility prompt under the INSTALLED binary's identity.
    let p = Process()
    p.executableURL = binURL
    p.arguments = ["ax-prompt"]
    try? p.run()
    p.waitUntilExit()

    print("installed: \(binURL.path)")
    print("LaunchAgent \(launchLabel) bootstrapped -- runs at login, 24/7.")
    if !AXIsProcessTrusted() {
        print("")
        print("ONE manual step (macOS requires it): System Settings >")
        print("Privacy & Security > Accessibility -> enable 'alight'.")
        print("The daemon arms itself automatically once granted.")
    }
}

func cmdUninstall() {
    let uid = getuid()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["bootout", "gui/\(uid)/\(launchLabel)"]
    try? p.run()
    p.waitUntilExit()
    try? FileManager.default.removeItem(at: plistURL)
    print("daemon stopped and LaunchAgent removed (binary + config kept).")
    print("full removal: rm -rf ~/.local/bin/alight ~/.config/alight ~/Library/Logs/alight.log")
}

func cmdLog(_ n: Int) {
    guard let text = try? String(contentsOf: logURL, encoding: .utf8) else {
        print("(no log yet)")
        return
    }
    print(text.split(separator: "\n").suffix(n).joined(separator: "\n"))
}

// MARK: - Entry point

let args = Array(CommandLine.arguments.dropFirst())

switch args.first {
case "daemon":
    let daemon = Daemon()
    daemon.start()
    RunLoop.main.run()

case "status", .none:
    cmdStatus()

case "on":
    mutateConfig { $0.enabled = true }
    print("hover-raise ON")

case "off":
    mutateConfig { $0.enabled = false }
    print("hover-raise OFF")

case "delay":
    guard args.count > 1, let ms = Double(args[1]), ms >= 0, ms <= 2000 else {
        print("usage: alight delay <ms 0-2000>  (0 = instant)")
        exit(1)
    }
    mutateConfig { $0.delayMs = ms }
    print("hover-raise: \(ms == 0 ? "instant" : "settle \(Int(ms))ms")")

case "ignore":
    switch args.count > 1 ? args[1] : "list" {
    case "add" where args.count > 2:
        mutateConfig { if !$0.ignoreApps.contains(args[2]) { $0.ignoreApps.append(args[2]) } }
        print("ignoring \(args[2])")
    case "remove" where args.count > 2:
        mutateConfig { $0.ignoreApps.removeAll { $0 == args[2] } }
        print("no longer ignoring \(args[2])")
    default:
        let list = Config.load(from: configURL).ignoreApps
        print(list.isEmpty ? "(no ignored apps)" : list.joined(separator: "\n"))
    }

case "install":
    cmdInstall()

case "uninstall":
    cmdUninstall()

case "log":
    cmdLog(args.count > 1 ? Int(args[1]) ?? 20 : 20)

case "version", "--version", "-v":
    print("alight 0.2.2")

case "ax-prompt":
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    print("axTrusted: \(AXIsProcessTrustedWithOptions(opts))")

default:
    print("""
    alight -- focus follows your pointer, invisibly
    usage:
      alight status                       show daemon state
      alight on | off                     toggle hover-raise
      alight delay <ms>                   settle delay (0 = instant)
      alight ignore [add|remove <id>]     apps that never hover-raise
      alight install | uninstall          manage the LaunchAgent
      alight log [n]                      show recent activity
    """)
}
