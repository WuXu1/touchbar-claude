import Cocoa
import ApplicationServices

struct AppUsage {
    var fiveHour: Double?, fiveReset: Double?
    var week: Double?, weekReset: Double?
    var active: Int?          // sessions the Claude app lists as running or waiting for you (cloud ones too)
    var at: Date
}

/// Plan usage (5-hour and weekly), read from the Claude desktop app's own window: its composer has a button
/// "Usage: 23% of 5-hour limit, Resets at 3:10 AM" (read live, no interaction), and pressing it opens a card with
/// both limits (read now and then, and closed straight away). The Claude app doesn't run status lines, so this is
/// the only place its plan usage is visible. Needs the same Accessibility permission as the status row.
final class ClaudeAppUsage {
    static let shared = ClaudeAppUsage()

    private let queue = DispatchQueue(label: "touchbarclaude.appusage", qos: .utility)
    private var busy = false
    private var lastRead = 0.0
    private var lastPopover = 0.0
    private(set) var usage: AppUsage?   // main thread only

    /// Call while the usage page is showing. The button is read every few seconds; the card (which flashes open in
    /// the Claude window for a moment) at most every 30 minutes, and not while you're working in the Claude window.
    func poll() {
        let now = CACurrentMediaTime()
        guard !busy, now - lastRead >= 3 else { return }
        lastRead = now
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ClaudeApp.desktopBundleId
        let since = now - lastPopover
        let popover = lastPopover == 0 || (since > 1800 && (!front || since > 10800))
        if popover { lastPopover = now }
        busy = true
        queue.async { [weak self] in
            guard let self else { return }
            let r = self.read(popover: popover)
            DispatchQueue.main.async {
                self.busy = false
                guard let r else { return }
                var u = self.usage ?? AppUsage(at: Date())
                if let f = r.fiveHour { u.fiveHour = f; u.fiveReset = r.fiveReset ?? u.fiveReset }
                if let w = r.week { u.week = w; u.weekReset = r.weekReset ?? u.weekReset }
                if let a = r.active { u.active = a }
                u.at = Date()
                self.usage = u
            }
        }
    }

    /// Read everything again at the next tick, flashing the usage card open if need be.
    func refreshNow() { lastRead = 0; lastPopover = 0 }

    // MARK: Reading (runs on `queue`)

    private func read(popover: Bool) -> AppUsage? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.desktopBundleId).first else { return nil }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var out = AppUsage(at: Date())
        out.active = Self.countActive(el)
        guard let button = Self.firstMatch(in: el, { Self.string($0, kAXTitleAttribute).hasPrefix("Usage:") }) else { return out }
        Self.parseButton(Self.string(button, kAXTitleAttribute), into: &out)
        if popover {
            AXUIElementPerformAction(button, kAXPressAction as CFString)
            var card: AXUIElement?
            for _ in 0..<15 {
                Thread.sleep(forTimeInterval: 0.1)
                card = Self.firstMatch(in: el) { Self.string($0, kAXTitleAttribute) == "Usage limits" && Self.string($0, kAXRoleAttribute) == "AXGroup" }
                if card != nil { break }
            }
            if let card { Self.parseCard(card, into: &out) }
            if card != nil {   // only close what this opened
                AXUIElementPerformAction(button, kAXPressAction as CFString)
                for _ in 0..<10 {
                    Thread.sleep(forTimeInterval: 0.1)
                    if Self.firstMatch(in: el, { Self.string($0, kAXTitleAttribute) == "Usage limits" && Self.string($0, kAXRoleAttribute) == "AXGroup" }) == nil { break }
                }
                if Self.firstMatch(in: el, { Self.string($0, kAXTitleAttribute) == "Usage limits" && Self.string($0, kAXRoleAttribute) == "AXGroup" }) != nil {
                    AXUIElementPerformAction(button, kAXCancelAction as CFString)
                }
            }
        }
        return out
    }

    private static func string(_ e: AXUIElement, _ a: String) -> String {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, a as CFString, &v)
        return v as? String ?? ""
    }

    private static func number(_ e: AXUIElement) -> Double? {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v)
        return (v as? NSNumber)?.doubleValue
    }

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        var k: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &k)
        return (k as? [AXUIElement]) ?? []
    }

    /// First element in the app's windows matching `test`.
    private static func firstMatch(in app: AXUIElement, _ test: (AXUIElement) -> Bool) -> AXUIElement? {
        var w: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &w)
        func walk(_ e: AXUIElement, _ d: Int) -> AXUIElement? {
            if d > 60 { return nil }
            if test(e) { return e }
            for c in children(e) { if let r = walk(c, d + 1) { return r } }
            return nil
        }
        for win in (w as? [AXUIElement]) ?? [] { if let r = walk(win, 0) { return r } }
        return nil
    }

    /// The sidebar lists every session as a link titled "<name> <state>": "Running", "Awaiting input", "Cloud"...
    private static func countActive(_ app: AXUIElement) -> Int? {
        var w: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &w)
        var n = 0, seen = false
        func walk(_ e: AXUIElement, _ d: Int) {
            if d > 60 { return }
            if string(e, kAXRoleAttribute) == "AXLink" {
                let t = string(e, kAXTitleAttribute)
                if !t.isEmpty {
                    seen = true
                    // Rows read "Name Running", "Name Awaiting input", or for a cloud session "Name Running Cloud", where
                    // "Running" describes the cloud environment (an idle session shows it too), not a turn in progress.
                    let cloud = t.hasSuffix(" Cloud")
                    let base = cloud ? String(t.dropLast(6)) : t
                    if base.hasSuffix(" Awaiting input") || (!cloud && base.hasSuffix(" Running")) { n += 1 }
                }
                return
            }
            for c in children(e) { walk(c, d + 1) }
        }
        for win in (w as? [AXUIElement]) ?? [] { walk(win, 0) }
        return seen ? n : nil
    }

    // MARK: Parsing

    /// "Usage: 23% of 5-hour limit, Resets at 3:10 AM"
    private static func parseButton(_ title: String, into u: inout AppUsage) {
        guard let re = try? NSRegularExpression(pattern: #"^Usage: ([\d.]+)% of (.+?) limit(?:, Resets (.+))?$"#) else { return }
        let ns = title as NSString
        guard let m = re.firstMatch(in: title, range: NSRange(location: 0, length: ns.length)),
              let pct = Double(ns.substring(with: m.range(at: 1))) else { return }
        let name = ns.substring(with: m.range(at: 2)).lowercased()
        let reset = m.range(at: 3).location == NSNotFound ? nil : parseReset(ns.substring(with: m.range(at: 3)))
        if name.contains("5-hour") || name.contains("5 hour") { u.fiveHour = pct; u.fiveReset = reset }
        else if name.contains("week") { u.week = pct; u.weekReset = reset }
    }

    /// The card's rows: a label, "Resets ...", then a level indicator titled with the label and valued in percent.
    private static func parseCard(_ card: AXUIElement, into u: inout AppUsage) {
        var items: [(role: String, text: String, value: Double?)] = []
        func collect(_ e: AXUIElement, _ d: Int) {
            if d > 40 { return }
            switch string(e, kAXRoleAttribute) {
            case "AXStaticText":
                let v = string(e, kAXValueAttribute)
                if !v.isEmpty { items.append(("AXStaticText", v, nil)) }
            case "AXLevelIndicator":
                items.append(("AXLevelIndicator", string(e, kAXTitleAttribute), number(e)))
            default: break
            }
            for c in children(e) { collect(c, d + 1) }
        }
        collect(card, 0)
        for (i, it) in items.enumerated() where it.role == "AXLevelIndicator" {
            guard let pct = it.value else { continue }
            let reset = items[..<i].last { $0.text.hasPrefix("Resets") }.flatMap { parseReset(String($0.text.dropFirst(6))) }
            let name = it.text.lowercased()
            if name.contains("5-hour") || name.contains("5 hour") {
                u.fiveHour = pct; u.fiveReset = reset
            } else if name.contains("week"), name.contains("all") || u.week == nil {
                u.week = pct; u.weekReset = reset
            }
        }
    }

    /// "at 3:10 AM" → the next 3:10 AM; "Sun 2:00 PM" → the next Sunday 2:00 PM.
    static func parseReset(_ raw: String) -> Double? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("at ") { s.removeFirst(3) }
        let parts = s.split(separator: " ").map(String.init)
        var weekday: Int?
        if let f = parts.first, f.count >= 3, let i = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"].firstIndex(of: String(f.lowercased().prefix(3))) {
            weekday = i + 1
        }
        let timePart = weekday != nil ? parts.dropFirst().joined(separator: " ") : s
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        var t: Date?
        for fmt in ["h:mm a", "h a", "H:mm"] { f.dateFormat = fmt; if let d = f.date(from: timePart) { t = d; break } }
        guard let t else { return nil }
        let cal = Calendar.current
        let hm = cal.dateComponents([.hour, .minute], from: t)
        var comps = DateComponents(hour: hm.hour, minute: hm.minute, second: 0)
        if let weekday { comps.weekday = weekday }
        return cal.nextDate(after: Date(), matching: comps, matchingPolicy: .nextTime)?.timeIntervalSince1970
    }
}
