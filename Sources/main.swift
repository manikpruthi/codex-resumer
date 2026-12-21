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

// MARK: - Diagnostics

enum Diag {
    private static let logger = Logger(subsystem: "com.manikpruthi.codexresumer", category: "resume")
    private static let queue = DispatchQueue(label: "com.manikpruthi.codexresumer.diag")
    private static let formatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
    }()
    private static let fileURL: URL = {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("CodexResumer.log")
    }()

    static func note(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        let line = formatter.string(from: Date()) + " " + message + "\n"
        queue.async {
            let files = FileManager.default
            if let size = try? files.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber,
               size.intValue > 1_000_000 {
                try? files.removeItem(at: fileURL)
            }
            guard let data = line.data(using: .utf8) else { return }
            guard let handle = try? FileHandle(forWritingTo: fileURL) else {
                try? data.write(to: fileURL)
                return
            }
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        }
    }
}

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

    struct Field {
        let element: AXUIElement
        let role: String
        let subrole: String?
        let hint: String
        let value: String?
        let placeholder: String?
        let classes: [String]
        let origin: CGPoint
        let size: CGSize
        let path: String
        let inFocusedWindow: Bool
    }

    struct Scan {
        var windows: [String] = []
        var fields: [Field] = []
        var visited = 0
        var unreadRoles = 0
        var unreadChildren = 0
    }

    /// Opens the chat, waits for Codex to show it, focuses the composer, types `text` and presses Return.
    static func send(_ text: String, to threadID: String, completion: @escaping (Bool, String) -> Void) {
        guard trusted else { completion(false, "Accessibility permission is off"); return }
        guard let url = URL(string: "codex://threads/\(threadID)") else { completion(false, "bad chat link"); return }
        guard NSWorkspace.shared.open(url) else { completion(false, "Codex didn’t open the chat"); return }
        enableAccessibility()
        waitForCodex(deadline: Date().addingTimeInterval(20)) { ok in
            guard ok else { completion(false, "Codex never came to the front"); return }
            // Give the chat view time to load before looking for the composer.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                compose(text, deadline: Date().addingTimeInterval(20), completion: completion)
            }
        }
    }

    /// Chromium builds its accessibility tree only after a client asks for it, and it does so
    /// asynchronously. Asking early lets the tree exist by the time the chat has loaded; walking
    /// immediately after asking finds a bare window with no chat box in it.
    static func enableAccessibility() {
        guard let codex = NSWorkspace.shared.runningApplications
            .first(where: { $0.bundleIdentifier == codexBundleID }) else { return }
        let app = AXUIElementCreateApplication(codex.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 1.0)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    private static func compose(_ text: String, deadline: Date, completion: @escaping (Bool, String) -> Void) {
        func retry(_ reason: String) {
            Diag.note("compose: \(reason)")
            guard Date() < deadline else { completion(false, reason); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                compose(text, deadline: deadline, completion: completion)
            }
        }

        guard codexIsFrontmost, let app = NSWorkspace.shared.frontmostApplication else {
            retry("Codex is not the front app"); return
        }
        let pid = app.processIdentifier
        let scan = scan(pid: pid)
        guard let field = best(scan.fields) else {
            retry("no chat box in Codex (walked \(scan.visited) elements, \(scan.unreadRoles) unreadable)"); return
        }
        let draft = (field.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if draft != text && (draft.hasPrefix(text) || draft.hasSuffix(text)) {
            // A previous attempt typed our message next to text that was already there.
            completion(false, "the chat box already holds the message plus other text"); return
        }
        if !draft.isEmpty && draft != text {
            // Codex parks a suggested prompt in the composer until you type over it or press Tab.
            // Typing over it is safe: the check below refuses to press Return unless the composer
            // ends up holding exactly our message, so a real draft is never sent.
            Diag.note("compose: typing over existing chat box text “\(draft.prefix(120))”")
        }
        guard AXUIElementSetAttributeValue(field.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            retry("couldn’t focus the chat box"); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard codexIsFrontmost else { retry("Codex lost focus"); return }
            guard isFocused(field.element, pid: pid) else { retry("the chat box didn’t take focus"); return }
            if draft == text {
                Diag.note("compose: message already in the chat box, pressing Return")
            } else {
                type(text)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard codexIsFrontmost else { completion(false, "Codex lost focus"); return }
                if draft != text {
                    if let entered = attribute(field.element, kAXValueAttribute) as? String {
                        let typed = entered.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard typed == text else {
                            Diag.note("compose: chat box holds “\(typed.prefix(160))” after typing “\(text)”")
                            completion(false, "the chat box had other text, so nothing was sent"); return
                        }
                    } else {
                        Diag.note("compose: chat box value unreadable, pressing Return unverified")
                    }
                }
                key(36) // Return
                Diag.note("compose: pressed Return in \(field.role) at \(field.path)")
                completion(true, "")
            }
        }
    }

    private static func waitForCodex(deadline: Date, _ done: @escaping (Bool) -> Void) {
        if codexIsFrontmost { done(true); return }
        if Date() > deadline { done(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { waitForCodex(deadline: deadline, done) }
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    /// Chromium reports focus on the element itself; identity with the app's focused element is the fallback.
    private static func isFocused(_ element: AXUIElement, pid: pid_t) -> Bool {
        if attribute(element, kAXFocusedAttribute) as? Bool == true { return true }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let focused = attribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(focused, element)
    }

    /// Reads every window of the app and collects the text fields. Reads only: no focus, no input.
    static func scan(pid: pid_t) -> Scan {
        var scan = Scan()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var windows: [(AXUIElement, Bool)] = []
        if let focused = element(attribute(app, kAXFocusedWindowAttribute)) { windows.append((focused, true)) }
        for window in attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            if let focused = windows.first?.0, CFEqual(window, focused) { continue }
            windows.append((window, false))
        }
        for (window, isFocused) in windows {
            let role = attribute(window, kAXRoleAttribute) as? String ?? "?"
            let title = attribute(window, kAXTitleAttribute) as? String ?? ""
            let origin = point(of: window) ?? .zero
            let size = size(of: window) ?? .zero
            scan.windows.append("\(role) “\(title)” focused=\(isFocused) "
                                + "at \(Int(origin.x)),\(Int(origin.y)) size \(Int(size.width))x\(Int(size.height))")
            walk(window, path: role, depth: 0, inFocusedWindow: isFocused, scan: &scan)
        }
        return scan
    }

    private static func walk(_ element: AXUIElement, path: String, depth: Int,
                             inFocusedWindow: Bool, scan: inout Scan) {
        guard scan.visited < 8000, depth < 80 else { return }
        scan.visited += 1
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) != .success {
            scan.unreadRoles += 1
        }
        let role = roleRef as? String ?? "?"
        let childPath = path + ">" + role

        let textRoles = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole] as [String]
        if textRoles.contains(role) {
            let subrole = attribute(element, kAXSubroleAttribute) as? String
            let placeholder = attribute(element, kAXPlaceholderValueAttribute) as? String
            let parts = [
                attribute(element, kAXTitleAttribute) as? String,
                attribute(element, kAXDescriptionAttribute) as? String,
                placeholder,
                attribute(element, kAXRoleDescriptionAttribute) as? String,
            ].compactMap { $0 }
            scan.fields.append(Field(element: element,
                                     role: role,
                                     subrole: subrole,
                                     hint: parts.joined(separator: " ").lowercased(),
                                     value: attribute(element, kAXValueAttribute) as? String,
                                     placeholder: placeholder,
                                     classes: classes(of: element),
                                     origin: point(of: element) ?? .zero,
                                     size: size(of: element) ?? .zero,
                                     path: childPath,
                                     inFocusedWindow: inFocusedWindow))
        }

        guard let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] else {
            scan.unreadChildren += 1
            return
        }
        for child in children {
            walk(child, path: childPath, depth: depth + 1, inFocusedWindow: inFocusedWindow, scan: &scan)
        }
    }

    static func score(_ field: Field) -> Int {
        var s = 0
        if field.inFocusedWindow { s += 100 }
        if field.subrole == kAXSearchFieldSubrole as String || field.hint.contains("search") { s -= 300 }
        if field.size.width < 40 || field.size.height < 8 { s -= 200 }
        let draft = (field.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.isEmpty || draft == field.placeholder { s += 40 }
        let words = ["message", "ask", "follow up", "reply", "prompt", "codex", "chat"]
        if words.contains(where: { field.hint.contains($0) }) { s += 60 }
        return s
    }

    /// Codex shows suggested prompts in their own box ("or write your own response"). Those are
    /// never the composer, and typing into them would send the suggestion instead of our message.
    static func isSuggestionWidget(_ field: Field) -> Bool {
        ["write your own", "suggest"].contains { field.hint.contains($0) }
    }

    static func best(_ fields: [Field]) -> Field? {
        fields.filter { !isSuggestionWidget($0) }.max { a, b in
            let sa = score(a), sb = score(b)
            if sa != sb { return sa < sb }
            return a.origin.y < b.origin.y // the composer sits at the bottom of the chat
        }
    }

    static func details(of field: Field) -> [String] {
        let classes = attribute(field.element, "AXDOMClassList") as? [String] ?? []
        let focused = attribute(field.element, kAXFocusedAttribute) as? Bool
        let characters = (attribute(field.element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
        return [
            "classes: \(classes.joined(separator: " "))",
            "focused attribute: \(focused.map(String.init) ?? "unreadable")",
            "characters: \(characters.map(String.init) ?? "unreadable")",
            "help: \(attribute(field.element, kAXHelpAttribute) as? String ?? "-")",
        ]
    }

    static func allAttributes(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(element, &names) == .success,
              let list = names as? [String] else { return [] }
        return list.sorted().map { "\($0) = \(describe(attribute(element, $0)))" }
    }

    static func describe(_ value: CFTypeRef?) -> String {
        guard let value else { return "nil" }
        let type = CFGetTypeID(value)
        if type == CFStringGetTypeID() {
            let text = (value as! NSString) as String
            return "“\(text.replacingOccurrences(of: "\n", with: "\\n").prefix(240))”"
        }
        if type == CFBooleanGetTypeID() { return (value as! NSNumber).boolValue ? "true" : "false" }
        if type == CFNumberGetTypeID() { return "\(value as! NSNumber)" }
        if type == AXValueGetTypeID() {
            let axValue = unsafeBitCast(value, to: AXValue.self)
            var point = CGPoint.zero
            var size = CGSize.zero
            var range = CFRange()
            switch AXValueGetType(axValue) {
            case .cgPoint: AXValueGetValue(axValue, .cgPoint, &point); return "point(\(Int(point.x)),\(Int(point.y)))"
            case .cgSize: AXValueGetValue(axValue, .cgSize, &size); return "size(\(Int(size.width))x\(Int(size.height)))"
            case .cfRange: AXValueGetValue(axValue, .cfRange, &range); return "range(\(range.location),\(range.length))"
            default: return "axvalue"
            }
        }
        if type == CFArrayGetTypeID() {
            let items = value as! [AnyObject]
            return "[" + items.prefix(14).map { describe($0 as CFTypeRef) }.joined(separator: ", ") + "]"
        }
        if type == AXUIElementGetTypeID() { return "<element>" }
        return "\(value)"
    }

    /// The field's own DOM classes plus those of the nodes it renders, which is where Codex marks
    /// placeholders and suggested prompts.
    private static func classes(of element: AXUIElement, depth: Int = 0) -> [String] {
        var found = attribute(element, "AXDOMClassList") as? [String] ?? []
        guard depth < 3 else { return found }
        for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            found += classes(of: child, depth: depth + 1)
        }
        return found
    }

    private static func point(of element: AXUIElement) -> CGPoint? {
        guard let value = attribute(element, kAXPositionAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cgPoint, &point) ? point : nil
    }

    private static func size(of element: AXUIElement) -> CGSize? {
        guard let value = attribute(element, kAXSizeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cgSize, &size) ? size : nil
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
            Diag.note("Could not read Codex history. Will retry.")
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
        Diag.note("Starting \(force ? "manual" : "automatic") resume for “\(chat.title)”")
        attempts[chat.turnID, default: 0] += 1
        lastAttempt[chat.threadID] = Date()
        let message = Settings.message
        Typist.send(message, to: chat.threadID) { [weak self] posted, reason in
            guard let self else { return }
            func next() {
                self.resume(queue: queue.suffix(from: queue.index(after: index)), previous: previous, force: force)
            }
            guard posted else {
                Diag.note("Could not send to “\(chat.title)”: \(reason)")
                self.status = "Couldn’t send to “\(chat.title)” — \(reason)"
                next()
                return
            }
            let deadline = Date().addingTimeInterval(12)
            func confirm() {
                if ChatDB.recordedResume(for: chat, message: message) {
                    Diag.note("Codex recorded the resume message for “\(chat.title)”")
                    self.status = "Resumed “\(chat.title)”"
                    next()
                } else if Date() >= deadline {
                    Diag.note("Could not confirm the resume message for “\(chat.title)” in Codex history")
                    self.status = "Couldn’t confirm resume for “\(chat.title)”"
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
    /// Read-only report of Codex's accessibility tree. It never focuses, clicks or types.
    static func axDump(to path: String) {
        var out: [String] = []
        out.append("date: \(Date())")
        out.append("accessibility trusted: \(Typist.trusted)")
        out.append("frontmost app: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
        guard let codex = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == codexBundleID }) else {
            out.append("Codex is not running")
            try? out.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            return
        }
        let pid = codex.processIdentifier
        out.append("codex pid: \(pid) active: \(codex.isActive)")

        // Chromium only builds its accessibility tree once a client asks for it, and it does so
        // asynchronously, so the first look can be the bare window.
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        for window in Typist.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            AXUIElementSetAttributeValue(window, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(window, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        Thread.sleep(forTimeInterval: 2.5)

        var outline: [String] = []
        for child in Typist.attribute(app, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            tree(child, depth: 0, into: &outline)
        }
        out.append("app children outline (\(outline.count) lines):")
        outline.forEach { out.append("  " + $0) }

        let started = Date()
        let scan = Typist.scan(pid: pid)
        out.append("scan: \(String(format: "%.2f", Date().timeIntervalSince(started)))s, \(scan.visited) elements, "
                   + "\(scan.unreadRoles) unreadable roles, \(scan.unreadChildren) unreadable children")
        out.append("windows (\(scan.windows.count)):")
        scan.windows.forEach { out.append("  " + $0) }

        let focused = Typist.element(Typist.attribute(app, kAXFocusedUIElementAttribute))
        out.append("app focused element: " + (focused.map {
            "\(Typist.attribute($0, kAXRoleAttribute) as? String ?? "?") "
                + "“\(Typist.attribute($0, kAXDescriptionAttribute) as? String ?? "")”"
        } ?? "none"))

        out.append("text fields (\(scan.fields.count)):")
        for (i, f) in scan.fields.enumerated() {
            out.append("[\(i)] score \(Typist.score(f)) role \(f.role) subrole \(f.subrole ?? "-") "
                       + "focusedWindow \(f.inFocusedWindow)"
                       + (focused.map { CFEqual($0, f.element) == true } == true ? " SAME AS APP FOCUSED ELEMENT" : ""))
            out.append("    path: \(f.path)")
            out.append("    frame: \(Int(f.origin.x)),\(Int(f.origin.y)) \(Int(f.size.width))x\(Int(f.size.height))")
            out.append("    hint: “\(f.hint)”")
            out.append("    classes: \(f.classes.joined(separator: " "))")
            out.append("    placeholder: “\(f.placeholder ?? "")”")
            out.append("    value: “\((f.value ?? "").replacingOccurrences(of: "\n", with: "\\n").prefix(160))”")
            Typist.details(of: f).forEach { out.append("    " + $0) }
        }

        if let chosen = Typist.best(scan.fields) {
            let i = scan.fields.firstIndex { CFEqual($0.element, chosen.element) } ?? -1
            out.append("would pick: field [\(i)]")
            out.append("chosen field attributes:")
            Typist.allAttributes(of: chosen.element).forEach { out.append("    " + $0) }
            var inside: [String] = []
            tree(chosen.element, depth: 0, into: &inside)
            out.append("chosen field subtree:")
            inside.forEach { out.append("    " + $0) }

            var ancestor = Typist.element(Typist.attribute(chosen.element, kAXParentAttribute))
            var level = 0
            while let current = ancestor, level < 3 {
                out.append("ancestor[\(level)] attributes:")
                Typist.allAttributes(of: current).forEach { out.append("    " + $0) }
                var around: [String] = []
                tree(current, depth: 0, into: &around)
                out.append("ancestor[\(level)] subtree:")
                around.forEach { out.append("    " + $0) }
                ancestor = Typist.element(Typist.attribute(current, kAXParentAttribute))
                level += 1
            }
        } else {
            out.append("would pick: nothing")
        }
        try? out.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private static func tree(_ element: AXUIElement, depth: Int, into out: inout [String]) {
        guard depth < 45, out.count < 700 else { return }
        let role = Typist.attribute(element, kAXRoleAttribute) as? String ?? "?"
        let label = Typist.attribute(element, kAXDescriptionAttribute) as? String
            ?? Typist.attribute(element, kAXTitleAttribute) as? String ?? ""
        let classes = (Typist.attribute(element, "AXDOMClassList") as? [String] ?? []).joined(separator: " ")
        let value = Typist.attribute(element, kAXValueAttribute) as? String
        let kids = Typist.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        var line = String(repeating: "  ", count: depth) + "\(role) “\(label.prefix(60))”"
        if !classes.isEmpty { line += " classes=[\(classes.prefix(120))]" }
        if let value, !value.isEmpty { line += " value=“\(value.replacingOccurrences(of: "\n", with: "\\n").prefix(80))”" }
        if !kids.isEmpty { line += " (\(kids.count) children)" }
        out.append(line)
        for child in kids { tree(child, depth: depth + 1, into: &out) }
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
if let i = args.firstIndex(of: "--axdump"), i + 1 < args.count {
    App.axDump(to: args[i + 1])
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
