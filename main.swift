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
    let codeHash: String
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

    init(targetURL: URL, codeHash: String, deadline: Date?, onFinish: @escaping () -> Void) {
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
        tapSource = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)

        launchTarget()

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
        if let d = deadline, Date() >= d { finish(); return }

        if target == nil || target!.isTerminated {
            target = bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            if target == nil {
                if Date().timeIntervalSince(lastLaunch) > 3 { launchTarget() }
                return
            }
        }
        guard let target else { return }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if panel?.isVisible == true {
            if frontPID == selfPID { return }   // user is typing the code
            panel?.orderOut(nil)
        }
        if frontPID != target.processIdentifier { bringTargetForward(target) }
        ensureFullscreen(target)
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

        let main = windows.first { w in
            var sub: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &sub)
            return (sub as? String) == (kAXStandardWindowSubrole as String)
        }
        guard let win = main else {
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
        if (fs as? Bool) != true {
            AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanTrue)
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

    func tryUnlock(_ code: String) -> Bool {
        guard sha256(code) == codeHash else { return false }
        finish()
        return true
    }

    private func finish() {
        timer?.invalidate()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        if let t = tap {
            CGEvent.tapEnable(tap: t, enable: false)
            if let s = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        }
        panel?.orderOut(nil)
        for app in hiddenApps where !app.isTerminated { app.unhide() }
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
        if locker.tryUnlock(field.stringValue) { return }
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

        let hint = NSTextField(wrappingLabelWithString: "While locked, press ⌃⌥⌘L to enter the code.")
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
    }

    @objc private func startLock() {
        guard popup.indexOfSelectedItem >= 0 else { return }
        let url = appURLs[popup.indexOfSelectedItem]
        guard code.stringValue.count >= 4 else { status.stringValue = "Code must be at least 4 characters."; return }
        guard code.stringValue == confirm.stringValue else { status.stringValue = "Codes don't match."; return }
        let mins = Double(minutes.stringValue) ?? 0

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(opts) else {
            status.stringValue = "Allow FocusLock in System Settings → Privacy & Security → Accessibility, then click Start again."
            return
        }

        let l = Locker(targetURL: url, codeHash: sha256(code.stringValue),
                       deadline: mins > 0 ? Date().addingTimeInterval(mins * 60) : nil,
                       onFinish: { NSApp.terminate(nil) })
        locker = l
        guard l.start() else {
            locker = nil
            status.stringValue = "Couldn't install the keyboard blocker. Re-check the Accessibility permission."
            return
        }
        code.stringValue = ""
        confirm.stringValue = ""
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var setup: SetupController?
    private var poweringOff = false

    func applicationDidFinishLaunching(_ n: Notification) {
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

        setup = SetupController()
        setup!.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Refuse Quit (Dock, AppleScript, etc.) while locked — except for logout/shutdown.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        (locker == nil || poweringOff) ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { locker == nil }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
