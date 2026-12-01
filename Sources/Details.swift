import Cocoa

/// What we know about one Claude Code session, read from its transcript (.jsonl).
/// Anything that isn't known for sure stays empty, and the details view hides it.
struct SessionDetails: Equatable {
    var model = ""            // e.g. "claude-opus-5-5", from the latest reply
    var effort = ""           // e.g. "medium", from the latest reply
    var contextTokens = 0     // tokens in the context window as of the latest reply
    var lastReply: Date?
    var project = ""
    var branch = ""

    var modelName: String { Self.prettyModel(model) }

    /// The model id without its "[1m]" marker or release date ("-20251001", or "@20251001" on Vertex).
    static func baseModel(_ id: String) -> String {
        id.replacingOccurrences(of: "[1m]", with: "")
            .replacingOccurrences(of: "[-@][0-9]{8}$", with: "", options: .regularExpression)
    }

    static func prettyModel(_ id: String) -> String {
        guard id.hasPrefix("claude-") else { return id }
        // The family may come before or after the version: claude-opus-5-5, claude-3-5-sonnet.
        let parts = baseModel(id).dropFirst(7).split(separator: "-").map(String.init)
        let isNumber = { (p: String) in p.allSatisfy { $0.isNumber || $0 == "." } }
        guard let family = parts.first(where: { !isNumber($0) }) else { return id }
        let version = parts.filter { isNumber($0) && $0.count <= 3 }.joined(separator: ".")
        return family.prefix(1).uppercased() + family.dropFirst() + (version.isEmpty ? "" : " " + version)
    }
}

/// Reads transcripts incrementally (only the bytes appended since the last read).
final class TranscriptReader {
    private struct Cache {
        var offset: UInt64 = 0
        var details = SessionDetails()
        var tail = Data()
    }
    private var cache: [String: Cache] = [:]
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// nil until the session's first message, when its transcript is created.
    func details(transcript path: String) -> SessionDetails? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var c = cache[path] ?? Cache()
        let size = (try? fh.seekToEnd()) ?? 0
        if size < c.offset { c = Cache() }   // file was rewritten
        if size > c.offset {
            try? fh.seek(toOffset: c.offset)
            let new = fh.readDataToEndOfFile()
            c.offset += UInt64(new.count)
            var lines = (c.tail + new).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            c.tail = Data(lines.removeLast())   // keep any half-written last line for next time
            for line in lines where !line.isEmpty { apply(Data(line), to: &c) }
        }
        cache[path] = c
        return c.details
    }

    private func apply(_ line: Data, to c: inout Cache) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if (obj["isSidechain"] as? Bool) == true { return }   // subagent traffic: not the main context
        if obj["subtype"] as? String == "compact_boundary" { c.details.contextTokens = 0 }   // unknown until the next reply
        guard obj["type"] as? String == "assistant", let msg = obj["message"] as? [String: Any],
              let model = msg["model"] as? String, model != "<synthetic>" else { return }   // synthetic: error notices, not replies
        let u = msg["usage"] as? [String: Any] ?? [:]
        let n = { (k: String) in (u[k] as? Int) ?? 0 }
        c.details.model = model
        c.details.effort = obj["effort"] as? String ?? ""
        c.details.lastReply = (obj["timestamp"] as? String).flatMap(iso.date)
        let ctx = n("input_tokens") + n("cache_read_input_tokens") + n("cache_creation_input_tokens")
        if ctx > 0 { c.details.contextTokens = ctx }
    }
}

func compactTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: n % 1_000_000 == 0 ? "%.0fM" : "%.1fM", Double(n) / 1_000_000) }
    if n >= 1000 { return "\(Int((Double(n) / 1000).rounded()))k" }
    return "\(n)"
}

/// Plan usage and context limit for one session, captured by the Touchbar Claude status line.
/// Only Claude Code in Terminal runs a status line, so other sessions have none of this.
struct Limits {
    static let freshFor: Double = 5 * 60   // plan usage is account-wide, so it goes out of date while you work elsewhere

    var fiveHour: Double?, fiveReset: Double?
    var week: Double?, weekReset: Double?
    var contextLimit: Int?

    /// This session's own status line numbers, topped up from other sessions where it has none
    /// (Claude app sessions never run a status line): plan usage is account-wide, so a Terminal
    /// session's fresh numbers hold for every session; the context limit comes from one on the same model.
    static func read(sessionId: String, details d: SessionDetails, now: Date = Date(),
                     dir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/claudebar/status")) -> Limits? {
        var l = own(sessionId: sessionId, details: d, now: now, dir: dir)
        if l?.fiveHour == nil, l?.week == nil, let u = AccountUsage.latest(now: now, dir: dir),
           now.timeIntervalSince(u.at) <= freshFor {
            if l == nil { l = Limits() }
            l?.fiveHour = u.fiveHour; l?.fiveReset = u.fiveReset
            l?.week = u.week; l?.weekReset = u.weekReset
        }
        if l?.contextLimit == nil, d.contextTokens > 0,
           let size = AccountUsage.contextLimit(model: d.model, tokens: d.contextTokens, dir: dir) {
            if l == nil { l = Limits() }
            l?.contextLimit = size
        }
        return l
    }

    private static func own(sessionId: String, details d: SessionDetails, now: Date, dir: URL) -> Limits? {
        let url = dir.appendingPathComponent("\(sessionId).json")
        let mine = ClaudeAccount.owns(url)   // plan usage from another account (before you switched) doesn't count
        guard let reply = d.lastReply,
              let saved = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              saved > reply.addingTimeInterval(-10),   // else left over from before the session moved elsewhere
              let data = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var l = Limits()
        if let w = o["context_window"] as? [String: Any], !(w["current_usage"] is NSNull),
           let id = (o["model"] as? [String: Any])?["id"] as? String,
           SessionDetails.baseModel(id) == SessionDetails.baseModel(d.model) {
            l.contextLimit = (w["context_window_size"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        }
        // Replies bring new numbers, so they must be saved after the latest one. The file is also rewritten
        // without new numbers, so their age counts from that reply.
        if mine, saved >= reply, now.timeIntervalSince(reply) <= freshFor, let rl = o["rate_limits"] as? [String: Any] {
            func window(_ key: String) -> (Double, Double)? {
                guard let w = rl[key] as? [String: Any], let used = (w["used_percentage"] as? NSNumber)?.doubleValue,
                      let reset = (w["resets_at"] as? NSNumber)?.doubleValue, reset > now.timeIntervalSince1970 else { return nil }
                return (used, reset)
            }
            if let (used, reset) = window("five_hour") { l.fiveHour = used; l.fiveReset = reset }
            if let (used, reset) = window("seven_day") { l.week = used; l.weekReset = reset }
        }
        return l
    }
}

enum DetailsRenderer {
    private static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)

    static func draw(_ c: CGContext, bounds: CGRect, details d: SessionDetails?, limits l: Limits?, leading: CGFloat = 54) {
        var x = bounds.minX + leading
        guard let d, d != SessionDetails() else {
            text("No details for this session yet", NSFont.systemFont(ofSize: 12), .init(white: 1, alpha: 0.6),
                 at: NSPoint(x: x, y: bounds.midY - 8))
            return
        }
        var first = true
        func chip(_ label: String, _ value: String, gauge pct: Double? = nil, gaugeWidth: CGFloat = 32,
                  ring: Double? = nil, joined: Bool = false, maxWidth: CGFloat = .greatestFiniteMagnitude) {
            let room = min(maxWidth, bounds.maxX - 4 - x - (first ? 0 : joined ? 14 : 17))
            guard room > (pct == nil ? 24 : gaugeWidth + 6 + width(value, valueFont)) + (ring == nil ? 0 : 20) else { return }
            if joined && !first {   // same group as the previous one: no divider
                x += 14
            } else if !first {
                c.setFillColor(CGColor(gray: 1, alpha: 0.15))
                c.fill(CGRect(x: x + 8, y: bounds.minY + 5, width: 1, height: bounds.height - 10))
                x += 17
            }
            first = false
            let vx = x + (pct == nil ? 0 : gaugeWidth + 6)
            text(label, labelFont, NSColor(white: 1, alpha: 0.45), at: NSPoint(x: x, y: bounds.minY + 1), maxWidth: room)
            if let pct { gauge(c, x: x, y: bounds.minY + 18, pct: pct, width: gaugeWidth) }
            text(value, valueFont, .white, at: NSPoint(x: vx, y: bounds.minY + 13), maxWidth: room - (vx - x))
            if let ring { DetailsRenderer.ring(c, center: CGPoint(x: vx + width(value, valueFont) + 14, y: bounds.minY + 20.5), fraction: ring) }
            x += min(room, ceil(max(width(label, labelFont), vx - x + width(value, valueFont) + (ring == nil ? 0 : 20))))
        }

        if !d.model.isEmpty { chip(d.effort.isEmpty ? "MODEL" : "MODEL · \(d.effort.uppercased())", d.modelName, maxWidth: 110) }
        if d.contextTokens > 0 {
            let limit = l?.contextLimit ?? Settings.contextWindow(model: d.model, tokens: d.contextTokens)
            chip("CONTEXT", "\(compactTokens(d.contextTokens)) / \(compactTokens(limit))",
                 ring: Double(d.contextTokens) / Double(limit))
        }
        // Plan limits: one group, each a progress bar with its label and reset time on top.
        func limit(_ name: String, _ used: Double, _ reset: Double, joined: Bool) {
            let label = "\(name) ↻\(resetIn(reset))", value = "\(Int(used.rounded()))%"
            let bar = max(44, ceil(width(label, labelFont) - width(value, valueFont)) - 6)
            chip(label, value, gauge: used / 100, gaugeWidth: bar, joined: joined)
        }
        if let used = l?.fiveHour, let reset = l?.fiveReset { limit("5 HOURS", used, reset, joined: false) }
        if let used = l?.week, let reset = l?.weekReset { limit("WEEK", used, reset, joined: l?.fiveHour != nil) }
        if !d.project.isEmpty { chip("PROJECT", d.project + (d.branch.isEmpty ? "" : " (\(d.branch))")) }
    }

    static func width(_ s: String, _ f: NSFont) -> CGFloat {
        NSAttributedString(string: s, attributes: [.font: f]).size().width
    }

    static func resetIn(_ epoch: Double) -> String {
        let m = Int(max(0, epoch - Date().timeIntervalSince1970) / 60)
        if m >= 24 * 60 { return "\(m / 1440)d\(m % 1440 / 60)h" }
        return m >= 60 ? "\(m / 60)h\(m % 60)m" : "\(m)m"
    }

    /// Green with plenty left, then yellow, orange and red as the limit gets close.
    static func usageColor(_ used: Double) -> CGColor {
        let stops: [(Double, (CGFloat, CGFloat, CGFloat))] = [
            (0.00, (0.40, 0.82, 0.47)),   // green
            (0.45, (0.40, 0.82, 0.47)),
            (0.60, (0.96, 0.80, 0.28)),   // yellow
            (0.75, (0.96, 0.80, 0.28)),
            (0.82, (0.97, 0.58, 0.25)),   // orange
            (0.90, (0.97, 0.58, 0.25)),
            (0.96, (0.92, 0.34, 0.33)),   // red
        ]
        let p = min(1, max(0, used))
        var lo = stops[0], hi = stops[stops.count - 1]
        for i in 0..<(stops.count - 1) where p >= stops[i].0 && p <= stops[i + 1].0 { lo = stops[i]; hi = stops[i + 1] }
        if p >= hi.0 { return CGColor(srgbRed: hi.1.0, green: hi.1.1, blue: hi.1.2, alpha: 1) }
        let f = CGFloat((p - lo.0) / max(0.0001, hi.0 - lo.0))
        return CGColor(srgbRed: lo.1.0 + (hi.1.0 - lo.1.0) * f, green: lo.1.1 + (hi.1.1 - lo.1.1) * f,
                       blue: lo.1.2 + (hi.1.2 - lo.1.2) * f, alpha: 1)
    }

    static func gauge(_ c: CGContext, x: CGFloat, y: CGFloat, pct: Double, width w: CGFloat = 32) {
        let h: CGFloat = 6, r = h / 2
        c.setFillColor(CGColor(gray: 1, alpha: 0.18))
        c.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil))
        c.fillPath()
        let p = min(1, max(0, pct))
        c.setFillColor(usageColor(p))
        c.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: max(h, w * CGFloat(p)), height: h), cornerWidth: r, cornerHeight: r, transform: nil))
        c.fillPath()
    }

    /// The Claude app's little progress ring: a faint track with a blue arc from the top, clockwise.
    static func ring(_ c: CGContext, center: CGPoint, radius: CGFloat = 6, fraction: Double) {
        c.saveGState()
        c.setLineWidth(2.2)
        c.setLineCap(.round)
        c.setStrokeColor(CGColor(gray: 1, alpha: 0.22))
        c.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        c.strokePath()
        let f = min(1, max(0.015, fraction))
        c.setStrokeColor(CGColor(srgbRed: 0.27, green: 0.56, blue: 0.98, alpha: 1))
        c.addArc(center: center, radius: radius, startAngle: -.pi / 2, endAngle: -.pi / 2 + .pi * 2 * CGFloat(f), clockwise: false)
        c.strokePath()
        c.restoreGState()
    }

    static func text(_ s: String, _ f: NSFont, _ col: NSColor, at p: NSPoint, maxWidth: CGFloat = .greatestFiniteMagnitude) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: col, .paragraphStyle: para])
        if maxWidth < .greatestFiniteMagnitude {
            a.draw(with: NSRect(x: p.x, y: p.y, width: maxWidth, height: f.pointSize + 5), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        } else {
            a.draw(at: p)
        }
    }
}
