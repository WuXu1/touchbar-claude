import Cocoa

// MARK: - The logged-in Claude account

/// Who is logged in to Claude Code, read from ~/.claude.json (re-read only when that file changes).
/// Logging out and in with another account changes it, and the Touch Bar follows.
struct ClaudeAccount: Equatable {
    var uuid: String, name: String, plan: String

    static var configURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] {
            let u = URL(fileURLWithPath: dir).appendingPathComponent(".claude.json")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return home.appendingPathComponent(".claude.json")
    }

    private static var cache: (stamp: Date?, account: ClaudeAccount?) = (nil, nil)
    private static let lock = NSLock()

    /// nil when logged out (or Claude Code has never logged in).
    static func current() -> ClaudeAccount? {
        lock.lock(); defer { lock.unlock() }
        let url = configURL
        let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let c = cache.stamp, c == stamp { return cache.account }
        var a: ClaudeAccount?
        if let data = try? Data(contentsOf: url),
           let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let acct = o["oauthAccount"] as? [String: Any], let uuid = acct["accountUuid"] as? String, !uuid.isEmpty {
            let email = acct["emailAddress"] as? String ?? ""
            var name = (acct["displayName"] as? String) ?? (acct["fullName"] as? String) ?? ""
            if name.isEmpty { name = email.split(separator: "@").first.map(String.init) ?? "Claude" }
            let type = (acct["organizationType"] as? String ?? "").lowercased()
            let plan = type.contains("max") ? "Max" : type.contains("pro") ? "Pro"
                : type.contains("team") ? "Team" : type.contains("enterprise") ? "Enterprise" : ""
            a = ClaudeAccount(uuid: uuid, name: name, plan: plan)
        }
        cache = (stamp, a)
        return a
    }

    /// Whether a status line snapshot was saved while this account was logged in. Snapshots from before
    /// this version (no tag) are trusted only while nobody is logged in to check against.
    static func owns(_ snapshot: URL, current: ClaudeAccount? = ClaudeAccount.current()) -> Bool {
        guard let current else { return true }
        let tag = snapshot.deletingPathExtension().appendingPathExtension("account")
        guard let saved = try? String(contentsOf: tag, encoding: .utf8) else { return false }
        return saved.trimmingCharacters(in: .whitespacesAndNewlines) == current.uuid
    }
}

// MARK: - Plan usage, shared by every session

/// Plan usage (5-hour and weekly) is account-wide, so whichever Terminal session's status line saw
/// it last knows it for all sessions, the Claude app's included (the app doesn't run status lines).
struct AccountUsage {
    var fiveHour: Double?, fiveReset: Double?
    var week: Double?, weekReset: Double?
    var at: Date   // when a status line last saved it

    static let statusDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/claudebar/status")

    static func latest(now: Date = Date(), dir: URL = statusDir) -> AccountUsage? {
        let account = ClaudeAccount.current()
        for (url, saved) in statusFiles(dir) {
            guard ClaudeAccount.owns(url, current: account), let o = json(url), let rl = o["rate_limits"] as? [String: Any] else { continue }
            func window(_ key: String) -> (Double, Double)? {
                guard let w = rl[key] as? [String: Any], let used = (w["used_percentage"] as? NSNumber)?.doubleValue,
                      let reset = (w["resets_at"] as? NSNumber)?.doubleValue, reset > now.timeIntervalSince1970 else { return nil }
                return (used, reset)
            }
            var u = AccountUsage(at: saved)
            if let (used, reset) = window("five_hour") { u.fiveHour = used; u.fiveReset = reset }
            if let (used, reset) = window("seven_day") { u.week = used; u.weekReset = reset }
            if u.fiveHour != nil || u.week != nil { return u }
        }
        return nil
    }

    /// The context window another session's status line reported for this exact model. Only
    /// trusted for a plain model id (no "[1m]" marker), and never when the context is already past it.
    static func contextLimit(model: String, tokens: Int, dir: URL = statusDir) -> Int? {
        guard !model.isEmpty else { return nil }
        let base = SessionDetails.baseModel(model)
        for (url, _) in statusFiles(dir) {
            guard let o = json(url), let id = (o["model"] as? [String: Any])?["id"] as? String,
                  !id.contains("[1m]"), SessionDetails.baseModel(id) == base,
                  let size = (o["context_window"] as? [String: Any])?["context_window_size"] as? Int,
                  size > 0, tokens <= size else { continue }
            return size
        }
        return nil
    }

    /// Status line snapshots, newest first.
    private static func statusFiles(_ dir: URL) -> [(URL, Date)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { u in (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate.map { (u, $0) } }
            .sorted { $0.1 > $1.1 }
    }

    private static func json(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}

// MARK: - Today's totals across every session

/// Tokens, prompts and sessions since midnight, read from all Claude Code transcripts
/// (Terminal and the Claude app alike). Reads only the bytes added since the last pass.
final class TodayStats {
    struct Totals: Equatable { var tokens = 0; var output = 0; var prompts = 0; var sessions = 0 }

    private(set) var totals = Totals()
    private var lastRun = -1e9
    private var busy = false
    private let queue = DispatchQueue(label: "touchbarclaude.todaystats", qos: .utility)

    // Only touched on `queue`.
    private var dayStart = Date.distantPast
    private var startISO = ""
    private var files: [String: (offset: UInt64, tail: Data)] = [:]
    private var replies: [String: (tokens: Int, output: Int)] = [:]   // per API reply, deduped by message id
    private var prompts = Set<String>()
    private var sessionIds = Set<String>()
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    func refresh(ifOlderThan age: Double) {
        let now = CACurrentMediaTime()
        guard !busy, now - lastRun >= age else { return }
        busy = true
        lastRun = now
        queue.async { [weak self] in
            guard let self else { return }
            let t = self.scan()
            DispatchQueue.main.async { self.totals = t; self.busy = false }
        }
    }

    private func scan() -> Totals {
        let start = Calendar.current.startOfDay(for: Date())
        if start != dayStart {   // a new day: start over
            dayStart = start
            startISO = iso.string(from: start)   // transcripts use the same UTC format, so strings compare in time order
            files = [:]; replies = [:]; prompts = []; sessionIds = []
        }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        if let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
            for case let url as URL in walk where url.pathExtension == "jsonl" {
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
                      let m = v.contentModificationDate, m >= start else { continue }
                read(url)
            }
        }
        var t = Totals()
        for r in replies.values { t.tokens += r.tokens; t.output += r.output }
        t.prompts = prompts.count
        t.sessions = sessionIds.count
        return t
    }

    private func read(_ url: URL) {
        guard let fh = FileHandle(forReadingAtPath: url.path) else { return }
        defer { try? fh.close() }
        var f = files[url.path] ?? (0, Data())
        let size = (try? fh.seekToEnd()) ?? 0
        if size < f.offset { f = (0, Data()) }   // rewritten
        guard size > f.offset else { return }
        try? fh.seek(toOffset: f.offset)
        let new = fh.readDataToEndOfFile()
        f.offset += UInt64(new.count)
        var lines = (f.tail + new).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        f.tail = Data(lines.removeLast())
        files[url.path] = f
        for line in lines where !line.isEmpty { apply(Data(line)) }
    }

    private func apply(_ line: Data) {
        guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let ts = o["timestamp"] as? String, ts >= startISO,
              let type = o["type"] as? String, let msg = o["message"] as? [String: Any] else { return }
        let sidechain = (o["isSidechain"] as? Bool) == true
        if type == "assistant" {
            guard let id = msg["id"] as? String, msg["model"] as? String != "<synthetic>",
                  let u = msg["usage"] as? [String: Any] else { return }
            let n = { (k: String) in (u[k] as? Int) ?? 0 }
            let out = n("output_tokens")
            let all = n("input_tokens") + n("cache_read_input_tokens") + n("cache_creation_input_tokens") + out
            let prev = replies[id]
            replies[id] = (max(prev?.tokens ?? 0, all), max(prev?.output ?? 0, out))   // a reply can span several lines
            if !sidechain, let sid = o["sessionId"] as? String { sessionIds.insert(sid) }
        } else if type == "user", !sidechain, (o["isMeta"] as? Bool) != true, (o["isCompactSummary"] as? Bool) != true,
                  let uuid = o["uuid"] as? String, Self.isPrompt(msg["content"]) {
            prompts.insert(uuid)
        }
    }

    /// Something you typed, not a tool result, command output or interruption notice.
    private static func isPrompt(_ content: Any?) -> Bool {
        func typed(_ s: String) -> Bool {
            !(s.hasPrefix("<local-command") || s.hasPrefix("Caveat:") || s.hasPrefix("[Request interrupted")
              || s.hasPrefix("<task-notification") || s.hasPrefix("<system-reminder"))
        }
        if let s = content as? String { return typed(s) }
        guard let parts = content as? [[String: Any]], !parts.contains(where: { $0["type"] as? String == "tool_result" }) else { return false }
        return parts.contains { $0["type"] as? String == "text" && typed($0["text"] as? String ?? "") }
    }
}

// MARK: - The stats page

final class StatsView: NSView {
    let model: StatusModel
    let today: TodayStats
    init(model: StatusModel, today: TodayStats) {
        self.model = model
        self.today = today
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        let (d, l) = model.detailInfo()
        StatsRenderer.draw(c, bounds: bounds, usage: model.accountUsage(), details: d, limits: l,
                           today: today.totals, active: model.activeSessionCount())
    }
}

/// A row of label-over-value "chips" with thin dividers, drawn left to right until the room runs out.
struct ChipRow {
    let c: CGContext
    let bounds: CGRect
    var x: CGFloat
    private var first = true
    static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)

    init(_ c: CGContext, bounds: CGRect, x: CGFloat) { self.c = c; self.bounds = bounds; self.x = x }

    /// `trailing` sits at the top right of the chip (the reset time over a usage bar); `ring` adds the Claude
    /// app's little progress ring after the value.
    mutating func chip(_ label: String, _ value: String, gauge pct: Double? = nil, gaugeWidth: CGFloat = 32,
                       trailing: String? = nil, ring: Double? = nil, joined: Bool = false, dim: Bool = false) {
        let w = DetailsRenderer.width
        let valueW = w(value, Self.valueFont)
        let valueX: CGFloat = pct == nil ? 0 : gaugeWidth + 6
        let sectionW = valueX + valueW + (ring == nil ? 0 : 20)
        let topW = w(label, Self.labelFont) + (trailing.map { w($0, Self.labelFont) + 14 } ?? 0)
        let need = max(sectionW, topW)
        let room = bounds.maxX - 4 - x - (first ? 0 : joined ? 14 : 17)
        // Leave a chip out rather than cut it off.
        guard room >= need else { return }
        if joined && !first {
            x += 14
        } else if !first {
            c.setFillColor(CGColor(gray: 1, alpha: 0.15))
            c.fill(CGRect(x: x + 8, y: bounds.minY + 5, width: 1, height: bounds.height - 10))
            x += 17
        }
        first = false
        DetailsRenderer.text(label, Self.labelFont, NSColor(white: 1, alpha: 0.45), at: NSPoint(x: x, y: bounds.minY + 1))
        if let trailing {
            DetailsRenderer.text(trailing, Self.labelFont, NSColor(white: 1, alpha: 0.45),
                                 at: NSPoint(x: x + need - w(trailing, Self.labelFont), y: bounds.minY + 1))
        }
        if let pct { DetailsRenderer.gauge(c, x: x, y: bounds.minY + 18, pct: pct, width: gaugeWidth) }
        DetailsRenderer.text(value, Self.valueFont, NSColor(white: 1, alpha: dim ? 0.55 : 1), at: NSPoint(x: x + valueX, y: bounds.minY + 13))
        if let ring { DetailsRenderer.ring(c, center: CGPoint(x: x + valueX + valueW + 14, y: bounds.minY + 20.5), fraction: ring) }
        x += need
    }
}

enum StatsRenderer {
    static func draw(_ c: CGContext, bounds: CGRect, usage u: AccountUsage?, details d: SessionDetails?,
                     limits l: Limits?, today t: TodayStats.Totals, active: Int) {
        var row = ChipRow(c, bounds: bounds, x: bounds.minX + 1)
        let w = DetailsRenderer.width

        // Plan usage: account-wide, so shown even for Claude app sessions. The bars share out whatever room
        // the other chips leave.
        let limits: [(String, Double, Double)] = [
            u?.fiveHour.flatMap { f in u?.fiveReset.map { ("5 HOURS", f, $0) } },
            u?.week.flatMap { f in u?.weekReset.map { ("WEEK", f, $0) } },
        ].compactMap { $0 }
        var context: (String, Double)?
        if let d, d.contextTokens > 0 {
            let limit = l?.contextLimit ?? Settings.contextWindow(model: d.model, tokens: d.contextTokens)
            context = ("\(compactTokens(d.contextTokens)) / \(compactTokens(limit))", Double(d.contextTokens) / Double(limit))
        }
        var others: CGFloat = 0, chips = limits.count
        for (_, _, _) in limits { others += 6 + w("100%", ChipRow.valueFont) }
        if let context { others += max(w("CONTEXT", ChipRow.labelFont), w(context.0, ChipRow.valueFont) + 20); chips += 1 }
        if Settings.showTokens { others += max(w("TOKENS TODAY", ChipRow.labelFont), w(compactTokens(t.tokens), ChipRow.valueFont)); chips += 1 }
        if Settings.showSessions { others += max(w("ACTIVE SESSIONS", ChipRow.labelFont), w("\(active)", ChipRow.valueFont)); chips += 1 }
        let age = u.map { Date().timeIntervalSince($0.at) } ?? 0
        if u != nil, age > Limits.freshFor { others += max(w("AS OF", ChipRow.labelFont), w(ago(age), ChipRow.valueFont)); chips += 1 }
        let room = bounds.width - 6 - others - CGFloat(max(0, chips - 1)) * 17
        let bar = limits.isEmpty ? 0 : min(190, max(90, room / CGFloat(limits.count)))

        if !limits.isEmpty {
            for (i, (name, used, reset)) in limits.enumerated() {
                row.chip(name, "\(Int(used.rounded()))%", gauge: used / 100, gaugeWidth: bar,
                         trailing: "↻\(DetailsRenderer.resetIn(reset))", joined: false && i > 0)
            }
            if age > Limits.freshFor { row.chip("AS OF", ago(age), dim: true) }
        } else {
            row.chip("PLAN USAGE", AXIsProcessTrusted() ? "open the Claude app" : "allow Accessibility", dim: true)
        }

        // The session the bar is about: how much of its context window is used.
        if let context { row.chip("CONTEXT", context.0, ring: context.1) }

        if Settings.showTokens { row.chip("TOKENS TODAY", compactTokens(t.tokens)) }
        if Settings.showSessions { row.chip("ACTIVE SESSIONS", "\(active)") }
    }

    private static func ago(_ s: Double) -> String {
        let m = Int(s / 60)
        if m < 60 { return "\(m)m ago" }
        if m < 24 * 60 { return "\(m / 60)h ago" }
        return "\(m / 1440)d ago"
    }
}
