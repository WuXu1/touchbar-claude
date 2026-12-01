import Cocoa
import ApplicationServices
import QuartzCore

/// The live status row of the Claude desktop app ("Reading", "Running a command", "Adding spinner... running"),
/// read from the app's accessibility tree so the bar shows exactly the words on screen, and changes when they do.
/// The app's row lags the hooks by a second or three (it updates when the app has processed the tool, not when the
/// tool starts), so the hooks' idea of what's happening is never used for these words: only the row itself.
/// Needs the Accessibility permission; without it the bar falls back to the hook's wording.
final class ClaudeAppText {
    static let shared = ClaudeAppText()

    private let queue = DispatchQueue(label: "touchbarclaude.apptext", qos: .userInitiated)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var wantUntil = 0.0                          // read the row until then (lock)
    private var latest: (text: String, at: Double)?      // lock
    private var lastSeen: (text: String, epoch: Double)? // lock
    private var rowIsUp = false                          // lock: the app is showing a "... running" row right now
    private var rowUpSince = 0.0                         // lock: epoch seconds when it appeared

    // Queue only.
    private var cachedRow: AXUIElement?
    private var lastWalk = 0.0
    private var lastNudge = 0.0
    private var enabledFor: pid_t = 0
    private var appEl: AXUIElement?
    private var appChecked = 0.0
    private static var asked = false

    /// The words on the app's row, if it was read in the last moment.
    var text: String? {
        lock.lock(); defer { lock.unlock() }
        guard let l = latest, CACurrentMediaTime() - l.at < 3 else { return nil }
        return l.text
    }

    /// The last words the row showed since `epoch` (seconds since 1970), even if it can't be read right now.
    func lastSeen(since epoch: Double) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let l = lastSeen, l.epoch >= epoch else { return nil }
        return l.text
    }

    /// Is the app showing a status row right now? For a session the hooks can't see (a cloud session) this is what
    /// "working" means.
    var rowActive: Bool { lock.lock(); defer { lock.unlock() }; return rowIsUp }

    /// When (seconds since 1970) the row that's up now first appeared.
    var rowSince: Double { lock.lock(); defer { lock.unlock() }; return rowUpSince }

    private func markUp(_ words: String) {   // `lock` held
        latest = (words, CACurrentMediaTime())
        lastSeen = (words, Date().timeIntervalSince1970)
        if !rowIsUp { rowIsUp = true; rowUpSince = Date().timeIntervalSince1970 }
    }

    private func markDown() {   // `lock` held
        rowIsUp = false
    }

    /// The app said something changed that could be a row appearing; look straight away (but not more than twice a second).
    func nudge() {
        queue.async { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            guard now - self.lastNudge >= 0.5 else { return }
            self.lastNudge = now
            self.lastWalk = 0
            self.tick()
        }
    }

    /// A button announced its title lost "running": if it's the row we follow, the row is over.
    func rowMayHaveEnded(_ element: AXUIElement) {
        queue.async { [weak self] in
            guard let self, let row = self.cachedRow, CFEqual(row, element) else { return }
            self.cachedRow = nil
            self.lock.lock(); self.markDown(); self.lock.unlock()
            TextMorph.kick()
        }
    }

    /// The app announced that its status row now says `words` (see ClaudeAppEvents): used at once.
    func rowChanged(_ row: AXUIElement, words: String) {
        lock.lock()
        markUp(words)
        lock.unlock()
        queue.async { [weak self] in self?.cachedRow = row }
        TextMorph.kick()   // draw the change on the very next frame, at full rate
    }

    /// Call every tick. `active`: Claude is working in the desktop app, so its row should be there.
    func poll(active: Bool) {
        guard active else { return }
        lock.lock()
        wantUntil = CACurrentMediaTime() + 1.5
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 0.4, leeway: .milliseconds(50))   // a safety net: the app announces changes itself
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
        lock.unlock()
    }

    // MARK: Reading (runs on `queue`, ten times a second while Claude is working)

    private func tick() {
        lock.lock(); let want = CACurrentMediaTime() < wantUntil; lock.unlock()
        guard want else { cachedRow = nil; return }
        lock.lock(); let hot = rowIsUp; lock.unlock()
        if !AXIsProcessTrusted(), !Self.asked {   // one standard macOS request per launch; the user decides
            Self.asked = true
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        guard AXIsProcessTrusted() else { return }
        let nowT = CACurrentMediaTime()
        if appEl == nil || nowT - appChecked > 3 {   // is the app still the same process?
            appChecked = nowT
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.desktopBundleId).first else { appEl = nil; cachedRow = nil; return }
            if enabledFor != app.processIdentifier || appEl == nil {
                let e = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetAttributeValue(e, "AXManualAccessibility" as CFString, kCFBooleanTrue)   // Electron builds its tree only when asked
                appEl = e
                enabledFor = app.processIdentifier
                cachedRow = nil
            }
        }
        guard let el = appEl else { return }

        // Cheap: ask the row we already found what it says now. When it has gone (or stopped saying "running"),
        // look for the new one, but not more than a few times a second, as that walks the whole window.
        var words = cachedRow.flatMap(Self.words)
        var walked = false
        if words == nil {
            cachedRow = nil
            let now = CACurrentMediaTime()
            // While a row is up (or was just) look again quickly; with none up, a slow look is a safety net for the
            // app's own announcements (which are what normally start us looking).
            if now - lastWalk >= (hot ? 0.15 : 1.5) {
                lastWalk = now
                cachedRow = Self.findRow(in: el)
                words = cachedRow.flatMap(Self.words)
                walked = true
            }
        }
        lock.lock()
        if let w = words { markUp(w) } else if walked { markDown() }
        lock.unlock()
    }

    private static func string(_ e: AXUIElement, _ a: String) -> String {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, a as CFString, &v)
        return v as? String ?? ""
    }

    /// An AXButton titled "<what it's doing> running": the words without the "running".
    private static func words(_ e: AXUIElement) -> String? {
        let t = string(e, kAXTitleAttribute)
        return t.hasSuffix(" running") && t.count > 8 ? String(t.dropLast(8)) : nil
    }

    /// The newest (lowest on screen) such button in the app's windows.
    private static func findRow(in app: AXUIElement) -> AXUIElement? {
        var w: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &w)
        var found: AXUIElement?
        func walk(_ e: AXUIElement, _ d: Int) {
            if d > 60 { return }
            let role = string(e, kAXRoleAttribute)
            if role == "AXLink" { return }   // sidebar rows
            if role == "AXButton", words(e) != nil { found = e }
            var k: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &k)
            for c in (k as? [AXUIElement]) ?? [] { walk(c, d + 1) }
        }
        for win in (w as? [AXUIElement]) ?? [] { walk(win, 0) }
        return found
    }
}
