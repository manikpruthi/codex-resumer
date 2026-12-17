// Codex Resumer — a tiny menu-bar app that continues Codex chats that stopped on a usage limit
// (5-hour or weekly) as soon as the limit resets.
//
// Detection: read-only SQLite query against ~/.codex/thread_history_1.sqlite every 60 s.
// Reset time: a short-lived `codex app-server` call (account/rateLimits/read), only when needed.
// Resume:     open codex://threads/<id> in the Codex desktop app and type the message + Return.

import AppKit
import ApplicationServices
import OSLog
import ServiceManagement

// MARK: - Typing into the Codex desktop app

enum Typist {
    static var trusted: Bool { AXIsProcessTrusted() }

    static func promptForAccess() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static var codexIsFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == codexBundleID
    }

    /// Opens the chat, waits for Codex to show it, focuses the composer, types `text` and presses Return.
    static func send(_ text: String, to threadID: String, completion: @escaping (Bool) -> Void) {
        guard trusted, let url = URL(string: "codex://threads/\(threadID)") else {
            completion(false); return
        }
        guard NSWorkspace.shared.open(url) else { completion(false); return }
        waitForCodex(deadline: Date().addingTimeInterval(20)) { ok in
            guard ok else { completion(false); return }
            // Give the chat view time to load before focusing the composer.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                guard codexIsFrontmost, let app = NSWorkspace.shared.frontmostApplication else {
                    completion(false); return
                }
                let pid = app.processIdentifier
                guard let composer = findComposer(pid: pid),
                      let value = attribute(composer, kAXValueAttribute) as? String else {
                    completion(false); return
                }
                let draft = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let placeholder = attribute(composer, kAXDescriptionAttribute) as? String
                guard draft.isEmpty || draft == placeholder,
                      AXUIElementSetAttributeValue(composer, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
                    completion(false); return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    guard isFocused(composer, pid: pid) else { completion(false); return }
                    type(text)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        guard isFocused(composer, pid: pid),
                              let entered = attribute(composer, kAXValueAttribute) as? String,
                              entered.trimmingCharacters(in: .whitespacesAndNewlines) == text else {
                            completion(false); return
                        }
                        key(36) // Return
                        completion(true)
                    }
                }
            }
        }
    }

    private static func waitForCodex(deadline: Date, _ done: @escaping (Bool) -> Void) {
        if codexIsFrontmost { done(true); return }
        if Date() > deadline { done(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { waitForCodex(deadline: deadline, done) }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func isFocused(_ composer: AXUIElement, pid: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let focused = attribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(focused, composer)
    }

    private static func findComposer(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let window = attribute(app, kAXFocusedWindowAttribute) else { return nil }
        var budget = 4000
        func walk(_ el: AXUIElement, depth: Int) -> AXUIElement? {
            guard budget > 0, depth < 55 else { return nil }
            budget -= 1
            if (attribute(el, kAXRoleAttribute) as? String) == kAXTextAreaRole as String,
               (attribute(el, "AXDOMClassList") as? [String])?.contains("ProseMirror") == true {
                return el
            }
            let children = attribute(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
            for child in children.reversed() {
                if let composer = walk(child, depth: depth + 1) { return composer }
            }
            return nil
        }
        return walk(window as! AXUIElement, depth: 0)
    }

    private static func type(_ text: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                e?.post(tap: .cghidEventTap)
            }
            i += 16
        }
    }

    private static func key(_ code: CGKeyCode) {
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
    }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private var timer: DispatchSourceTimer?

    private let logger = Logger(subsystem: "com.manikpruthi.codexresumer", category: "resume")
    private var paused: [PausedChat] = []
    private var historyUnavailable = false
    private var limits: Limits?
    private var limitsFetchedAt = Date.distantPast
    private var fetching = false
    private var resuming = false
    private var attempts: [String: Int] = [:]      // failed turn id → resume attempts
    private var lastAttempt: [String: Date] = [:]  // thread id → last time we typed into it
    private var status = ""

    /// Paused chats the user wants resumed (ticked in the menu).
    private var selected: [PausedChat] {
        ResumePolicy.selectedChats(paused, excluded: Settings.excluded)
    }

    private var readyToRetry: [PausedChat] {
        let now = Date()
        return selected.filter { chat in
            (attempts[chat.turnID] ?? 0) < ResumePolicy.maxAttemptsPerTurn
                && now.timeIntervalSince(lastAttempt[chat.threadID] ?? .distantPast) >= ResumePolicy.threadCooldown
        }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu

        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 60, leeway: .seconds(10))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.tick() }
        updateIcon()
    }

    @discardableResult
    private func reloadPaused() -> Bool {
        let chats = ChatDB.pausedChats()
        if chats == nil && !historyUnavailable {
            logger.error("Could not read Codex history. Will retry.")
        }
        historyUnavailable = chats == nil
        if let chats { paused = chats }
        updateIcon()
        return chats != nil
    }

    // Poll live usage once per tick while a selected paused chat can be resumed.
    private func tick() {
        guard reloadPaused(), Settings.enabled, !readyToRetry.isEmpty, !resuming else { return }
        refreshLimits()
    }

    private func refreshLimits() {
        guard !fetching else { return }
        fetching = true
        CodexCLI.readLimits { [weak self] snapshot in
            guard let self else { return }
            self.fetching = false
            self.limits = snapshot
            self.limitsFetchedAt = Date()

            // A refresh started by the menu also satisfies a pending automatic check.
            if Settings.enabled, !self.resuming, !self.readyToRetry.isEmpty {
                switch snapshot?.allowed {
                case true?:
                    self.status = ""
                    self.resumeAll()
                case false?:
                    self.status = "Waiting for Codex usage to become available"
                case nil:
                    self.status = "Couldn't verify Codex usage. Checking again shortly."
                }
            }
            self.updateIcon()
            self.rebuildMenu()
        }
    }

    private func resumeAll(force: Bool = false) {
        guard reloadPaused() else { return }
        let due = force ? selected : readyToRetry
        guard !due.isEmpty else { return }
        guard Typist.trusted else {
            status = "Needs Accessibility permission to type into Codex"
            updateIcon()
            return
        }
        resume(queue: due[...], previous: NSWorkspace.shared.frontmostApplication, force: force)
    }

    private func resume(queue: ArraySlice<PausedChat>, previous: NSRunningApplication?, force: Bool) {
        let historyReady = reloadPaused()
        // A chat may have continued or been unticked while an earlier chat was being resumed.
        let selectedTurns = Set(selected.map(\.turnID))
        guard historyReady, (force || Settings.enabled),
              let index = queue.firstIndex(where: { selectedTurns.contains($0.turnID) }) else {
            resuming = false
            if let previous, previous.bundleIdentifier != codexBundleID,
               previous.bundleIdentifier != Bundle.main.bundleIdentifier {
                previous.activate()
            }
            updateIcon()
            rebuildMenu()
            return
        }
        let chat = queue[index]
        resuming = true
        if force {
            logger.notice("Starting manual resume")
        } else {
            logger.notice("Starting automatic resume")
        }
        attempts[chat.turnID, default: 0] += 1
        lastAttempt[chat.threadID] = Date()
        let message = Settings.message
        Typist.send(message, to: chat.threadID) { [weak self] posted in
            guard let self else { return }
            func next() {
                self.resume(queue: queue.suffix(from: queue.index(after: index)), previous: previous, force: force)
            }
            guard posted else {
                self.logger.error("Could not send resume message to Codex")
                self.status = "Couldn't send to “\(chat.title)”"
                next()
                return
            }
            let deadline = Date().addingTimeInterval(12)
            func confirm() {
                if ChatDB.recordedResume(for: chat, message: message) {
                    self.logger.notice("Codex recorded the resume message")
                    self.status = "Resumed “\(chat.title)”"
                    next()
                } else if Date() >= deadline {
                    self.logger.error("Could not confirm resume message in Codex history")
                    self.status = "Couldn't confirm resume for “\(chat.title)”"
                    next()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: confirm)
                }
            }
            confirm()
        }
    }

    // MARK: UI

    private func updateIcon() {
        let name = selected.isEmpty ? "arrow.clockwise.circle" : "pause.circle"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Codex Resumer")
        img?.isTemplate = true
        item.button?.image = img
        item.button?.appearsDisabled = !Settings.enabled
        let n = selected.count
        if historyUnavailable {
            item.button?.toolTip = "Couldn’t read Codex history. Retrying shortly."
        } else if paused.isEmpty {
            item.button?.toolTip = "Codex Resumer — no paused chats"
        } else if n == 0 {
            item.button?.toolTip = "\(paused.count) paused · none selected to resume"
        } else {
            item.button?.toolTip = "\(n) to resume"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        reloadPaused()
        rebuildMenu()
        if Date().timeIntervalSince(limitsFetchedAt) > 60 { refreshLimits() }
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        func info(_ s: String) {
            let i = NSMenuItem(title: s, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        func action(_ s: String, _ sel: Selector, key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: s, action: sel, keyEquivalent: key)
            i.target = self
            menu.addItem(i)
            return i
        }

        if let l = limits {
            if let p = l.primary { info(Self.line(p.minutes >= 1440 ? "Weekly" : "5-hour", p)) }
            if let s = l.secondary { info(Self.line(s.minutes >= 1440 ? "Weekly" : "5-hour", s)) }
        } else {
            info(fetching ? "Reading usage…" : "Usage unknown")
        }

        menu.addItem(.separator())
        if historyUnavailable {
            info("Couldn’t read Codex history. Retrying shortly.")
        }
        if paused.isEmpty {
            if !historyUnavailable { info("No chats paused by a limit") }
        } else {
            if selected.isEmpty {
                info("All paused chats skipped. Click a chat to include it.")
            } else {
                info("Paused chats — tick to auto-resume")
            }
            let skip = Settings.excluded
            for c in paused {
                let retry = (attempts[c.turnID] ?? 0) >= ResumePolicy.maxAttemptsPerTurn && !skip.contains(c.threadID) ? " · retry manually" : ""
                let i = action(Self.clip(c.title) + retry, #selector(toggleChat(_:)))
                i.representedObject = c.threadID
                i.state = skip.contains(c.threadID) ? .off : .on
                i.toolTip = "Click to include or skip · hold ⌥ to open in Codex"
                // Holding Option swaps the row for "Open in Codex".
                let open = action("Open “\(Self.clip(c.title, 34))” in Codex", #selector(openChat(_:)))
                open.representedObject = c.threadID
                open.keyEquivalentModifierMask = .option
                open.isAlternate = true
            }
            let now = action("Resume Selected Now", #selector(resumeNow))
            now.isEnabled = !selected.isEmpty && !historyUnavailable
        }
        if !status.isEmpty { info(status) }

        menu.addItem(.separator())
        if !Typist.trusted {
            _ = action("Grant Accessibility Access…", #selector(grantAccess))
        }
        let auto = action("Auto-Resume After Reset", #selector(toggleEnabled))
        auto.state = Settings.enabled ? .on : .off
        _ = action("Message: “\(Self.clip(Settings.message, 24))”…", #selector(editMessage))
        let login = action("Launch at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        _ = action("Quit", #selector(quit), key: "q")
    }

    @objc private func openChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let url = URL(string: "codex://threads/\(id)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        var skip = Settings.excluded
        if skip.contains(id) { skip.remove(id) } else { skip.insert(id) }
        Settings.excluded = skip
        updateIcon()
        tick()
    }

    @objc private func resumeNow() { if !resuming { resumeAll(force: true) } }

    @objc private func grantAccess() { Typist.promptForAccess() }

    @objc private func toggleEnabled() {
        Settings.enabled.toggle()
        updateIcon()
        tick()
    }

    @objc private func editMessage() {
        let alert = NSAlert()
        alert.messageText = "Message sent when a limit resets"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = Settings.message
        alert.accessoryView = field
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let v = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { Settings.message = v }
        }
    }

    @objc private func toggleLogin() {
        let s = SMAppService.mainApp
        do {
            if s.status == .enabled { try s.unregister() } else { try s.register() }
        } catch {
            status = "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Formatting

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "h:mm a"; return f
    }()
    private static let dayFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE h:mm a"; return f
    }()

    static func fmt(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? timeFmt.string(from: d) : dayFmt.string(from: d)
    }

    static func line(_ name: String, _ w: Window) -> String {
        let reset = w.resetsAt.map { " · resets \(fmt($0))" } ?? ""
        return "\(name): \(Int(w.usedPercent.rounded()))% used\(reset)"
    }

    static func clip(_ s: String, _ n: Int = 40) -> String {
        s.count > n ? String(s.prefix(n - 1)) + "…" : s
    }
}

// MARK: - CLI helpers (`--dump` prints state, `--snapshot <png>` renders the menu for docs)

extension App {
    /// The menu's text lines, built from live data. Waits for the usage read.
    static func menuLines() -> [String] {
        let paused = ChatDB.pausedChats()
        var limits: Limits?
        let done = DispatchSemaphore(value: 0)
        CodexCLI.readLimits { limits = $0; done.signal() }
        while done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        var lines: [String] = []
        if let l = limits {
            for w in [l.primary, l.secondary].compactMap({ $0 }) {
                lines.append(line(w.minutes >= 1440 ? "Weekly" : "5-hour", w))
            }
            lines.append("Ordinary usage allowed: \(l.allowed.map { String($0) } ?? "unknown")")
        } else {
            lines.append("Usage unknown (codex not found or no response)")
        }
        let skip = Settings.excluded
        lines.append("Auto-resume enabled: \(Settings.enabled)")
        if paused == nil {
            lines.append("Couldn’t read Codex history")
        } else if paused?.isEmpty == true {
            lines.append("No chats paused by a limit")
        } else {
            lines.append(paused?.allSatisfy { skip.contains($0.threadID) } == true
                         ? "All paused chats skipped. Click a chat to include it."
                         : "Paused chats — tick to auto-resume")
        }
        lines += (paused ?? []).map { "\(skip.contains($0.threadID) ? "    " : "✓ ")\(clip($0.title))  [\($0.threadID)]" }
        lines.append("Accessibility trusted: \(Typist.trusted)")
        return lines
    }

    static func snapshot(to path: String) {
        let raw = menuLines().filter {
            !$0.hasPrefix("Ordinary usage allowed:") && !$0.hasPrefix("Accessibility") && !$0.hasPrefix("Auto-resume enabled:")
        }
        let rows: [(String, Bool)] = raw.map { line in
            let isChat = line.range(of: #"\[[0-9a-f-]+\]$"#, options: .regularExpression) != nil
            return (line.replacingOccurrences(of: #"\s+\[[0-9a-f-]+\]"#, with: "",
                                              options: .regularExpression), isChat)
        } + [("—", false), ("Resume Selected Now", true), ("—", false),
               ("✓ Auto-Resume After Reset", true), ("Message: “\(Settings.message)”…", true),
               ("Launch at Login", true), ("—", false), ("Quit", true)]
        let w: CGFloat = 340, rowH: CGFloat = 22, pad: CGFloat = 8
        let h = pad * 2 + rows.reduce(0) { $0 + ($1.0 == "—" ? 10 : rowH) }
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w * scale),
                                         pixelsHigh: Int(h * scale), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = NSSize(width: w, height: h)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(white: 0.97, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: w, height: h), xRadius: 10, yRadius: 10).fill()
        var y = h - pad
        for (text, active) in rows {
            if text == "—" {
                y -= 10
                NSColor(white: 0.85, alpha: 1).setFill()
                NSRect(x: 12, y: y + 4.5, width: w - 24, height: 1).fill()
                continue
            }
            y -= rowH
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.menuFont(ofSize: 13),
                .foregroundColor: active ? NSColor.black : NSColor(white: 0.5, alpha: 1),
            ]
            (text as NSString).draw(at: NSPoint(x: 16, y: y + 3), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

let args = CommandLine.arguments
if args.contains("--dump") {
    App.menuLines().forEach { print($0) }
    exit(0)
}
if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    App.snapshot(to: args[i + 1])
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
