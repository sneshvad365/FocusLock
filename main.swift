// FocusLock — pins one app fullscreen and blocks everything else until a code is entered.
// Unlock hotkey while locked: Control + Option + Command + L

import Cocoa
import ApplicationServices
import CryptoKit

func sha256(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

enum Key {
    static let tab: Int64 = 48, grave: Int64 = 50, q: Int64 = 12, h: Int64 = 4, m: Int64 = 46
    static let space: Int64 = 49, w: Int64 = 13, esc: Int64 = 53, f: Int64 = 3, d: Int64 = 2, l: Int64 = 37
    static let missionControl: Int64 = 160, launchpad: Int64 = 131
}

var locker: Locker?
let recorder = Recorder()
let defaultCode = "change-me"   // used when both code fields are left empty

/// The root-owned helper installed by install-focuslock.sh. It keeps the lock state where only an
/// admin can change it, blocks websites during a lock, and ends a lock only when given the right code.
/// A root watchdog reopens FocusLock (still locked) whenever a lock is running and FocusLock isn't.
enum Helper {
    static let tool = "/usr/local/libexec/focuslock-helper"
    static var installed: Bool { FileManager.default.isExecutableFile(atPath: tool) }

    struct LockState { let target: URL; let deadline: Date?; let session: URL }

    @discardableResult
    static func run(_ args: [String], input: String? = nil) -> (status: Int32, output: String) {
        guard installed else { return (-1, "") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", tool] + args
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardInput = inp
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        if let input { inp.fileHandleForWriting.write(Data((input + "\n").utf8)) }
        try? inp.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The running lock, if any.
    static func status() -> LockState? {
        let r = run(["status"])
        guard r.status == 0 else { return nil }
        var d: [String: String] = [:]
        for line in r.output.split(separator: "\n") {
            if let eq = line.firstIndex(of: "=") { d[String(line[..<eq])] = String(line[line.index(after: eq)...]) }
        }
        guard let t = d["target"], let s = d["session"] else { return nil }
        let dl = Double(d["deadline"] ?? "0") ?? 0
        return LockState(target: URL(fileURLWithPath: t), deadline: dl > 0 ? Date(timeIntervalSince1970: dl) : nil,
                         session: URL(fileURLWithPath: s))
    }
}

/// During a lock, switches off the ChatGPT app's built-in browser and computer-control features
/// (stored in ~/.codex/config.toml) and switches them off again if they're turned back on.
/// Your own settings are saved to a backup file and put back when the lock ends.
enum ChatGPTFeatures {
    static let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
    static let backup = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FocusLock/chatgpt-features.backup")
    static let plugins = ["browser@openai-bundled", "computer-use@openai-bundled", "unified-computer-use@openai-bundled"]

    private static func header(_ p: String) -> String { "[plugins.\"\(p)\"]" }

    /// Current value of each plugin's `enabled` (nil = not set in the file).
    private static func values(_ lines: [String]) -> [String: Bool?] {
        var out: [String: Bool?] = [:]
        for p in plugins {
            out[p] = .some(nil)
            guard let h = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header(p) }) else { continue }
            for line in lines[(h + 1)...] {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("[") { break }
                if t.hasPrefix("enabled") && t.contains("=") { out[p] = t.hasSuffix("true") ; break }
            }
        }
        return out
    }

    /// Sets each plugin's `enabled` (nil = remove the setting).
    private static func apply(_ lines: [String], _ want: [String: Bool?]) -> [String] {
        var lines = lines
        for p in plugins {
            guard let value = want[p] else { continue }
            if let h = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header(p) }) {
                var i = h + 1
                var found = false
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("[") {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("enabled") && t.contains("=") {
                        if let v = value { lines[i] = "enabled = \(v)" } else { lines.remove(at: i) }
                        found = true
                        break
                    }
                    i += 1
                }
                if !found, let v = value { lines.insert("enabled = \(v)", at: h + 1) }
            } else if let v = value {
                if lines.last?.isEmpty == false { lines.append("") }
                lines += [header(p), "enabled = \(v)"]
            }
        }
        return lines
    }

    private static func read() -> [String]? {
        guard let s = try? String(contentsOf: config, encoding: .utf8) else { return nil }
        return s.components(separatedBy: "\n")
    }

    private static func write(_ lines: [String]) {
        try? lines.joined(separator: "\n").write(to: config, atomically: true, encoding: .utf8)
    }

    /// Switches the features off. Returns true if anything had to be changed.
    @discardableResult
    static func disable() -> Bool {
        guard let lines = read() else { return false }
        let current = values(lines)
        if !FileManager.default.fileExists(atPath: backup.path) {
            try? FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            let text = plugins.map { p -> String in
                switch current[p] ?? nil { case .some(true): return "\(p)=true"; case .some(false): return "\(p)=false"; case .none: return "\(p)=unset" }
            }.joined(separator: "\n")
            try? text.write(to: backup, atomically: true, encoding: .utf8)
        }
        guard plugins.contains(where: { (current[$0] ?? nil) != false }) else { return false }
        write(apply(lines, Dictionary(uniqueKeysWithValues: plugins.map { ($0, Bool?.some(false)) })))
        return true
    }

    /// Puts the user's own settings back (if a backup exists) and removes the backup.
    static func restore() {
        guard let text = try? String(contentsOf: backup, encoding: .utf8) else { return }
        var want: [String: Bool?] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, plugins.contains(parts[0]) else { continue }
            want[parts[0]] = parts[1] == "true" ? true : parts[1] == "false" ? false : Bool?.none
        }
        if let lines = read() { write(apply(lines, want)) }
        try? FileManager.default.removeItem(at: backup)
        recLog("ChatGPT browser/computer-use settings restored")
    }
}

/// While locked, plain stop signals (kill / killall) are ignored. Force-quit (SIGKILL) can't be ignored;
/// the watchdog reopens FocusLock instead.
func ignoreStopSignals(_ ignore: Bool) {
    for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] { signal(sig, ignore ? SIG_IGN : SIG_DFL) }
}

private let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    guard let l = locker else { return Unmanaged.passUnretained(event) }
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let t = l.tap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if (type == .keyDown || type == .keyUp) && l.shouldBlock(event, isDown: type == .keyDown) {
        return nil
    }
    return Unmanaged.passUnretained(event)
}

// MARK: - Locker

final class Locker {
    let targetURL: URL
    let bundleID: String?
    let codeHash: String?   // nil when resuming a lock: then only the helper can check the code
    let deadline: Date?
    let onFinish: () -> Void

    var target: NSRunningApplication?
    var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var hiddenApps: [NSRunningApplication] = []
    private var panel: UnlockPanel?
    private var lastFullscreenCheck = Date.distantPast
    private var lastLaunch = Date.distantPast
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private var preexistingPIDs = Set<pid_t>()      // apps already open when the lock started
    private var quitRequested: [pid_t: Date] = [:]  // apps we asked to quit, and when
    private var reopenAtUnlock: [URL] = []           // apps that were open before the lock
    private var fullscreenFailures = 0
    private var lastFeatureCheck = Date.distantPast

    init(targetURL: URL, codeHash: String?, deadline: Date?, onFinish: @escaping () -> Void) {
        self.targetURL = targetURL
        self.bundleID = Bundle(url: targetURL)?.bundleIdentifier
        self.codeHash = codeHash
        self.deadline = deadline
        self.onFinish = onFinish
    }

    func start() -> Bool {
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .defaultTap, eventsOfInterest: CGEventMask(mask),
                                        callback: tapCallback, userInfo: nil) else { return false }
        tap = t
        ignoreStopSignals(true)
        preexistingPIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        tapSource = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)

        // Switch off ChatGPT's built-in browser and computer control. If ChatGPT is already open it
        // has to restart to pick that up; the regular checks reopen it.
        if ChatGPTFeatures.disable() {
            recLog("Switched off ChatGPT's browser and computer-use features")
            if let id = bundleID { NSRunningApplication.runningApplications(withBundleIdentifier: id).forEach { $0.terminate() } }
            lastLaunch = Date()
        } else {
            launchTarget()
        }

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didLaunchApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.tick()
            })
        }
        let t2 = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t2, forMode: .common)
        timer = t2
        return true
    }

    private func launchTarget() {
        lastLaunch = Date()
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: targetURL, configuration: cfg) { app, _ in
            DispatchQueue.main.async { if let app { self.target = app } }
        }
    }

    private func tick() {
        if let d = deadline, Date() >= d { deadlineReached(); return }

        if target == nil || target!.isTerminated {
            target = bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            if target == nil {
                if Date().timeIntervalSince(lastLaunch) > 3 { launchTarget() }
                return
            }
        }
        guard let target else { return }
        quitOtherApps(target)

        // Every 2 s: if the browser / computer-use features were switched back on in ChatGPT's
        // settings, switch them off again and restart ChatGPT so it takes effect.
        if Date().timeIntervalSince(lastFeatureCheck) > 2 {
            lastFeatureCheck = Date()
            if ChatGPTFeatures.disable() {
                recLog("ChatGPT's browser/computer-use was switched back on — switched off and restarting ChatGPT")
                target.terminate()
                lastLaunch = Date()
                return
            }
        }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if panel?.isVisible == true {
            if frontPID == selfPID { return }   // user is typing the code
            panel?.orderOut(nil)
        }
        if frontPID != target.processIdentifier { bringTargetForward(target) }
        ensureFullscreen(target)
    }

    /// Which apps may not run during a lock: every normal app except the locked one and Finder,
    /// plus third-party menu-bar apps and helpers (ChatGPT Computer Use, Raycast, Dropbox…).
    /// Apple's own background agents and helpers bundled inside another app are left alone.
    private func mustQuit(_ app: NSRunningApplication, target: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        if app.isTerminated || pid == selfPID || pid == target.processIdentifier { return false }
        if app.bundleIdentifier == "com.apple.finder" { return false }
        if (app.bundleURL?.path ?? "").contains(".app/Contents/Frameworks/") { return false }
        switch app.activationPolicy {
        case .regular: return true
        case .accessory: return !(app.bundleIdentifier ?? "").hasPrefix("com.apple.")
        default: return false
        }
    }

    /// Quits every app that mustQuit, including ones opened during the lock (e.g. Chrome started
    /// by ChatGPT or a second copy of FocusLock). Force-quits anything still open after 5 seconds.
    /// Apps that were open before the lock are reopened when it ends.
    private func quitOtherApps(_ target: NSRunningApplication) {
        for app in NSWorkspace.shared.runningApplications where mustQuit(app, target: target) {
            let pid = app.processIdentifier
            if let asked = quitRequested[pid] {
                if Date().timeIntervalSince(asked) > 5 { app.forceTerminate() }
                continue
            }
            quitRequested[pid] = Date()
            let name = app.localizedName ?? app.bundleIdentifier ?? "app"
            if preexistingPIDs.contains(pid) {
                if let url = app.bundleURL, app.bundleIdentifier != Bundle.main.bundleIdentifier,
                   !reopenAtUnlock.contains(url) { reopenAtUnlock.append(url) }
                recLog("Quit \(name) (was open before the lock)")
            } else {
                recLog("Quit \(name) (opened during the lock)")
            }
            app.terminate()
        }
    }

    private func bringTargetForward(_ target: NSRunningApplication) {
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && !app.isHidden
            && app.processIdentifier != target.processIdentifier && app.processIdentifier != selfPID {
            if app.hide() { hiddenApps.append(app) }
        }
        if target.isHidden { target.unhide() }
        let el = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetAttributeValue(el, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        target.activate(options: [.activateAllWindows])
    }

    private func ensureFullscreen(_ target: NSRunningApplication) {
        guard Date().timeIntervalSince(lastFullscreenCheck) > 1.5 else { return }
        lastFullscreenCheck = Date()

        let el = AXUIElementCreateApplication(target.processIdentifier)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &ref) == .success,
              let windows = ref as? [AXUIElement] else { return }

        func isStandard(_ w: AXUIElement) -> Bool {
            var sub: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &sub)
            return (sub as? String) == (kAXStandardWindowSubrole as String)
        }
        func area(_ w: AXUIElement) -> CGFloat {
            var v: CFTypeRef?
            var size = CGSize.zero
            if AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &v) == .success, let v {
                AXValueGetValue(v as! AXValue, .cgSize, &size)
            }
            return size.width * size.height
        }
        // Prefer the app's main (or focused) window; otherwise its largest normal window.
        // (ChatGPT also has small helper windows, which the old "first window" pick could hit.)
        var mainRef: CFTypeRef?
        var win: AXUIElement?
        for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] where win == nil {
            if AXUIElementCopyAttributeValue(el, attr as CFString, &mainRef) == .success, let m = mainRef,
               isStandard(m as! AXUIElement) { win = (m as! AXUIElement) }
        }
        if win == nil { win = windows.filter(isStandard).max { area($0) < area($1) } }
        guard let win else {
            // No window open: "reopen" the app so it creates one.
            if Date().timeIntervalSince(lastLaunch) > 4 { launchTarget() }
            return
        }

        var minimized: CFTypeRef?
        AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minimized)
        if (minimized as? Bool) == true {
            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        var fs: CFTypeRef?
        AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fs)
        if (fs as? Bool) == true { fullscreenFailures = 0; return }

        let err = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanTrue)
        fullscreenFailures += 1
        if fullscreenFailures == 1 || fullscreenFailures % 20 == 0 {
            recLog("Fullscreen not on yet (attempt \(fullscreenFailures), result \(err.rawValue))")
        }
        // If fullscreen keeps failing, at least stretch the window over the whole screen.
        if fullscreenFailures >= 3, let screen = NSScreen.main {
            var origin = CGPoint(x: screen.frame.minX, y: 0)
            var size = screen.frame.size
            if let p = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, p) }
            if let s = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, s) }
        }
    }

    func shouldBlock(_ e: CGEvent, isDown: Bool) -> Bool {
        let k = e.getIntegerValueField(.keyboardEventKeycode)
        let f = e.flags
        let cmd = f.contains(.maskCommand), opt = f.contains(.maskAlternate)
        let ctrl = f.contains(.maskControl), fn = f.contains(.maskSecondaryFn)

        if cmd && opt && ctrl && k == Key.l {
            if isDown { DispatchQueue.main.async { self.showUnlock() } }
            return true
        }
        if k == Key.missionControl || k == Key.launchpad { return true }
        if cmd && [Key.tab, Key.grave, Key.q, Key.h, Key.m, Key.space, Key.w].contains(k) { return true }
        if cmd && opt && (k == Key.esc || k == Key.d) { return true }   // Force Quit, Dock toggle
        if opt && !cmd && !ctrl && k == Key.space { return true }       // ChatGPT quick-ask bar (⌥Space)
        if cmd && ctrl && k == Key.f { return true }                     // exit fullscreen
        if fn && !cmd && k == Key.f { return true }                      // Globe+F fullscreen toggle
        if ctrl && (123...126).contains(k) { return true }              // Spaces / Mission Control
        if ctrl && (18...29).contains(k) { return true }                // Ctrl+number Space switching
        return false
    }

    private func showUnlock() {
        if panel == nil { panel = UnlockPanel(locker: self) }
        panel!.present()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Checks the code. With the protected helper installed, the helper checks it (and refuses a wrong
    /// one), so the lock can't be ended any other way. Calls back on the main thread.
    func tryUnlock(_ code: String, completion: @escaping (Bool) -> Void) {
        guard Helper.installed else {
            let ok = codeHash != nil && sha256(code) == codeHash
            if ok { finish() }
            completion(ok)
            return
        }
        DispatchQueue.global().async {
            let ok = Helper.run(["unlock"], input: code).status == 0
            DispatchQueue.main.async {
                if ok { self.finish() }
                completion(ok)
            }
        }
    }

    /// Auto-unlock time reached: the helper ends the lock itself once its deadline has passed.
    private func deadlineReached() {
        timer?.invalidate()
        if Helper.installed { Helper.run(["unlock"], input: "") }
        finish()
    }

    private func finish() {
        timer?.invalidate()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        if let t = tap {
            CGEvent.tapEnable(tap: t, enable: false)
            if let s = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        }
        panel?.orderOut(nil)
        recorder.stop {}
        ChatGPTFeatures.restore()
        ignoreStopSignals(false)
        recLog("Unlocked")
        for app in hiddenApps where !app.isTerminated { app.unhide() }
        // Reopen the apps that were open before the lock, in the background.
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        for url in reopenAtUnlock { NSWorkspace.shared.openApplication(at: url, configuration: cfg) }
        if !reopenAtUnlock.isEmpty { recLog("Reopened \(reopenAtUnlock.count) apps that were open before the lock") }
        locker = nil
        onFinish()
    }
}

// MARK: - Unlock prompt

final class UnlockPanel: NSPanel {
    private weak var locker: Locker?
    private let field = NSSecureTextField()
    private let message = NSTextField(labelWithString: "Enter the unlock code")
    private var fails = 0

    init(locker: Locker) {
        self.locker = locker
        super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "FocusLock"
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false

        field.placeholderString = "Code"
        field.target = self
        field.action = #selector(submit)
        let button = NSButton(title: "Unlock", target: self, action: #selector(submit))
        button.keyEquivalent = "\r"

        let stack = NSStackView(views: [message, field, button])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        field.widthAnchor.constraint(equalToConstant: 288).isActive = true
        contentView = stack
    }

    override var canBecomeKey: Bool { true }

    func present() {
        field.stringValue = ""
        center()
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(field)
    }

    @objc private func submit() {
        guard field.isEnabled, let locker else { return }
        let code = field.stringValue
        field.isEnabled = false
        message.stringValue = "Checking…"
        locker.tryUnlock(code) { [weak self] ok in
            guard let self, !ok else { return }
            self.field.isEnabled = true
            self.wrongCode()
            self.makeFirstResponder(self.field)
        }
    }

    private func wrongCode() {
        fails += 1
        field.stringValue = ""
        if fails >= 3 {
            fails = 0
            field.isEnabled = false
            message.stringValue = "Too many wrong attempts — wait 30 s"
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                self?.field.isEnabled = true
                self?.message.stringValue = "Enter the unlock code"
            }
        } else {
            message.stringValue = "Wrong code"
        }
    }

    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
}

// MARK: - Setup window

final class SetupController: NSObject {
    let window: NSWindow
    private let popup = NSPopUpButton()
    private let code = NSSecureTextField()
    private let confirm = NSSecureTextField()
    private let minutes = NSTextField(string: "0")
    private let status = NSTextField(wrappingLabelWithString: "")
    private var appURLs: [URL] = []

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 260),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "FocusLock"
        window.isReleasedWhenClosed = false

        let fm = FileManager.default
        for dir in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"] {
            let items = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
            appURLs += items.filter { $0.hasSuffix(".app") }.map { URL(fileURLWithPath: dir).appendingPathComponent($0) }
        }
        appURLs.sort { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
        popup.addItems(withTitles: appURLs.map { $0.deletingPathExtension().lastPathComponent })
        if let i = appURLs.firstIndex(where: { $0.lastPathComponent == "ChatGPT.app" }) { popup.selectItem(at: i) }

        for f in [code, confirm, minutes] { f.widthAnchor.constraint(equalToConstant: 220).isActive = true }
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Lock to app:"), popup],
            [NSTextField(labelWithString: "Unlock code:"), code],
            [NSTextField(labelWithString: "Confirm code:"), confirm],
            [NSTextField(labelWithString: "Auto-unlock after (min, 0 = never):"), minutes],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10

        let hint = NSTextField(wrappingLabelWithString: "Leave both code fields empty to use the default code. While locked, press ⌃⌥⌘L to enter the code. While locked, a screenshot is saved every 15 seconds.\n\nStart Lock closes all other apps (including Claude) and reopens them when you unlock. Save your work first.")
        hint.textColor = .secondaryLabelColor
        status.textColor = .systemRed
        status.preferredMaxLayoutWidth = 420
        let start = NSButton(title: "Start Lock", target: self, action: #selector(startLock))
        start.keyEquivalent = "\r"

        let stack = NSStackView(views: [grid, hint, status, start])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        window.contentView = stack
        window.center()
        if !Helper.installed {
            status.stringValue = "Protection isn't set up: locks can be stopped and websites aren't blocked. Run sudo ./install-focuslock.sh in the FocusLock folder."
        }
    }

    @objc private func startLock() {
        guard popup.indexOfSelectedItem >= 0 else { return }
        let url = appURLs[popup.indexOfSelectedItem]
        var chosen = code.stringValue
        if chosen.isEmpty && confirm.stringValue.isEmpty {
            chosen = defaultCode
        } else {
            guard chosen.count >= 4 else { status.stringValue = "Code must be at least 4 characters."; return }
            guard chosen == confirm.stringValue else { status.stringValue = "Codes don't match."; return }
        }
        let mins = Double(minutes.stringValue) ?? 0

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(opts) else {
            status.stringValue = "Allow FocusLock in System Settings → Privacy & Security → Accessibility, then click Start again."
            return
        }

        let deadline = mins > 0 ? Date().addingTimeInterval(mins * 60) : nil
        let sessionDir = recorder.newSessionDir()

        // Register the lock with the protected helper first: from now on only the code ends it,
        // and the watchdog brings FocusLock back if it is stopped.
        if Helper.installed {
            let input = [url.path, sha256(chosen), String(Int(deadline?.timeIntervalSince1970 ?? 0)), sessionDir.path]
                .joined(separator: "\n")
            let r = Helper.run(["lock"], input: input)
            guard r.status == 0 else {
                status.stringValue = r.status == 3 ? "A lock is already running." : "Couldn't start the protected lock (error \(r.status))."
                return
            }
        }

        let l = Locker(targetURL: url, codeHash: sha256(chosen), deadline: deadline,
                       onFinish: { [weak self] in self?.showAgain() })
        locker = l
        guard l.start() else {
            locker = nil
            if Helper.installed { Helper.run(["unlock"], input: chosen) }
            status.stringValue = "Couldn't install the keyboard blocker. Re-check the Accessibility permission."
            return
        }
        recorder.start(in: sessionDir)
        code.stringValue = ""
        confirm.stringValue = ""
        status.stringValue = ""
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    // After unlocking, go back to the setup window; the app (and recording) keep running.
    func showAgain() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var setup: SetupController?
    private var poweringOff = false

    func applicationDidFinishLaunching(_ n: Notification) {
        // Only one FocusLock at a time. A second copy must leave immediately and touch nothing —
        // in particular it must not switch website blocking off while the first copy is locked.
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.focuslock")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
        if !others.isEmpty { exit(0) }

        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit FocusLock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.poweringOff = true
        }

        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in recorder.restart() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in recorder.restart() }
        setup = SetupController()

        // A lock is still running (FocusLock was stopped, force-quit, or the Mac restarted): resume it
        // straight away, in the same screenshot folder, without showing the setup window.
        if let state = Helper.status() {
            ignoreStopSignals(true)
            NSApp.setActivationPolicy(.accessory)
            let l = Locker(targetURL: state.target, codeHash: nil, deadline: state.deadline,
                           onFinish: { [weak self] in self?.setup?.showAgain() })
            locker = l
            if l.start() {
                recorder.start(in: state.session)
                recLog("Lock resumed after FocusLock was restarted")
                return
            }
            locker = nil
            recLog("Couldn't resume the lock: no Accessibility permission")
        }
        Helper.run(["sync"])   // no lock: make sure no website block or DNS filter is left over
        ChatGPTFeatures.restore()   // …and that ChatGPT's own settings are back (if a lock ended abnormally)

        setup!.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Refuse Quit (Dock, AppleScript, etc.) while locked — except for logout/shutdown, after which
    // the watchdog reopens FocusLock, still locked, as soon as someone logs in.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard locker == nil || poweringOff else { return .terminateCancel }
        recorder.stop { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Clicking the Dock icon reopens the setup window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if locker == nil { setup?.showAgain() }
        return true
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
