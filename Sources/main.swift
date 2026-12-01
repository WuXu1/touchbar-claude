import Cocoa
import QuartzCore

// MARK: - Private Touch Bar API (the same calls Pock / MTMR use to own the Touch Bar globally)

enum PrivateTouchBar {
    private static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW)

    static func setControlStripPresence(_ id: NSTouchBarItem.Identifier, _ on: Bool) {
        guard let sym = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") else { return }
        typealias F = @convention(c) (CFString, Bool) -> Void
        unsafeBitCast(sym, to: F.self)(id.rawValue as CFString, on)
    }

    static func showCloseBox(_ on: Bool) {
        guard let sym = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return }
        typealias F = @convention(c) (Bool) -> Void
        unsafeBitCast(sym, to: F.self)(on)
    }

    static func addSystemTrayItem(_ item: NSTouchBarItem) {
        let sel = NSSelectorFromString("addSystemTrayItem:")
        guard let m = class_getClassMethod(NSTouchBarItem.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBarItem) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBarItem.self, sel, item)
    }

    static func present(_ bar: NSTouchBar, trayId: NSTouchBarItem.Identifier) {
        // The placement: variant (what Pock and MTMR use) is the one that honours "no close box".
        let psel = NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
        let placement = UserDefaults.standard.object(forKey: "tbPlacement") as? Int ?? 0
        if placement >= 0, let m = class_getClassMethod(NSTouchBar.self, psel) {
            typealias P = @convention(c) (AnyClass, Selector, NSTouchBar, Int, NSString) -> Void
            unsafeBitCast(method_getImplementation(m), to: P.self)(NSTouchBar.self, psel, bar, placement, trayId.rawValue as NSString)
            return
        }
        let sel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBar, NSString) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar, trayId.rawValue as NSString)
    }

    static func minimize(_ bar: NSTouchBar) {
        let sel = NSSelectorFromString("minimizeSystemModalTouchBar:")
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBar) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar)
    }
}

// MARK: - Status model (reads the files the Claude Code hook writes)

final class StatusModel {
    struct Session { var id: String; var state: String; var since: Double; var workStart: Double; var updated: Double; var tool: String; var desc = ""; var descStart = 0.0; var mount = 0.0; var turn = 0.0 }

    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/claudebar/sessions")
    static let doneHold: Double = 60         // wave the flag this long, then go back to idle
    static let staleWorking: Double = 20 * 60

    private(set) var mood: Mood = .idle
    private(set) var animStart = CACurrentMediaTime()
    private(set) var sessions: [Session] = []
    private var lastPoll = 0.0
    private var preview: (mood: Mood, until: Double)?
    var onMoodChange: ((Mood) -> Void)?

    func tick() {
        let now = CACurrentMediaTime()
        // Switching session in the Claude app shouldn't wait for the next look at the session files.
        let viewedNow = DesktopSessions.shared.viewed
        if viewedNow != seenViewed { seenViewed = viewedNow; lastPoll = 0 }
        guard now - lastPoll >= 0.4 else { return }
        lastPoll = now
        sessions = Self.readSessions()
        if let c = cloudSession(Date().timeIntervalSince1970) { sessions.append(c) }
        scope = computeScope()
        var m = computeMood()
        // Claude desktop app: read its own status row so the bar's words match the screen. While you're viewing a
        // cloud session the row is also how we know it's working, so keep an eye out for it then too.
        let desktopWorking = m == .working && (focusSession.map { s in
            isDesktop(s.id) && DesktopSessions.shared.viewed == s.id   // the window shows its row
        } ?? false)
        ClaudeAppText.shared.poll(active: desktopWorking || DesktopSessions.shared.untrackedViewedTitle != nil)
        DesktopSessions.shared.poll()
        DesktopSessions.shared.pollView()
        if let p = preview {
            if now < p.until { m = p.mood } else { preview = nil }
        }
        setMood(m)
    }

    func startPreview(_ m: Mood) {
        preview = (m, CACurrentMediaTime() + (m == .done ? 20 : 12))
        mood = m == .idle ? .working : .idle   // force a change so the animation restarts
        lastPoll = 0
        tick()
    }

    private func setMood(_ m: Mood) {
        guard m != mood else { return }
        mood = m
        animStart = CACurrentMediaTime()
        onMoodChange?(m)
    }

    private static func readSessions() -> [Session] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        let now = Date().timeIntervalSince1970
        var out: [Session] = []
        for f in files where !f.hasPrefix(".") {
            let url = dir.appendingPathComponent(f)
            guard let s = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if !isClaudeSession(f) { continue }
            let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 4).map(String.init)
            guard parts.count >= 4, let since = Double(parts[1]), let ws = Double(parts[2]), let up = Double(parts[3]) else { continue }
            if now - up > 12 * 3600 { try? fm.removeItem(at: url); continue }   // abandoned session
            var sess = Session(id: f, state: parts[0], since: since, workStart: ws, updated: up, tool: parts.count > 4 ? parts[4] : "")
            if sess.state == "working" {
                let d = dir.deletingLastPathComponent().appendingPathComponent("desc/\(f)")
                if let t = try? String(contentsOf: d, encoding: .utf8) {
                    let l = t.components(separatedBy: "\n")
                    if l.count > 1, !l[1].isEmpty { sess.desc = l[1]; sess.descStart = ws }   // the Claude app's timer runs from your prompt
                    if l.count > 2, let m = Double(l[2]) { sess.mount = m }   // when the Claude app started this row
                    if l.count > 3, let t = Double(l[3]) { sess.turn = t }    // and when your prompt went in
                }
            }
            out.append(sess)
        }
        return out
    }

    /// Claude only: not a headless `claude -p` / SDK run, and not one launched from opencode.
    private static func isClaudeSession(_ sid: String) -> Bool {
        let url = dir.deletingLastPathComponent().appendingPathComponent("meta/\(sid)")
        guard let lines = (try? String(contentsOf: url, encoding: .utf8))?.components(separatedBy: "\n") else { return true }
        if lines.count > 2, lines[2].lowercased().contains("opencode") { return false }
        if lines.count > 7, lines[7] == "sdk-cli" { return false }
        return true
    }

    /// The sessions the bar is about, recomputed every tick and whenever you switch session.
    /// - Exactly one session is active (working, or waiting for you): that one, whichever you're looking at.
    /// - Several are: the one you last viewed (the one you're on if it's active, else the most recently viewed).
    /// - None: the one you're viewing, so the bar shows its state; if it isn't one the hooks know, all of them.
    private var scope: [Session] = []
    private var effectiveScope: [Session] { scope.isEmpty ? sessions : scope }
    private var seenViewed: String?

    private func computeScope() -> [Session] {
        guard Settings.followViewed else { return sessions }
        let now = Date().timeIntervalSince1970
        let active = sessions.filter { s in
            s.state == "waiting" || (s.state == "working" && now - s.updated < Self.staleWorking && isLive(s))
        }
        let viewed = DesktopSessions.shared.viewed
        switch active.count {
        case 0:
            if let v = viewed, let s = sessions.first(where: { $0.id == v }) { return [s] }
            return sessions
        case 1:
            return active
        default:
            if let v = viewed, let s = active.first(where: { $0.id == v }) { return [s] }
            let best = active.max { a, b in
                let fa = DesktopSessions.shared.focusedAt(cli: a.id) ?? 0, fb = DesktopSessions.shared.focusedAt(cli: b.id) ?? 0
                return fa != fb ? fa < fb : a.updated < b.updated
            }
            return best.map { [$0] } ?? active
        }
    }

    var working: [Session] {
        let now = Date().timeIntervalSince1970
        return effectiveScope.filter { $0.state == "working" && now - $0.updated < Self.staleWorking && isLive($0) }
    }

    // Esc / Stop in Claude doesn't fire the Stop hook, and a killed session never fires SessionEnd, so a
    // "working" session also has to still have a running process and not have been interrupted.
    private var liveCache: [String: (at: Double, updated: Double, live: Bool)] = [:]
    private func isLive(_ s: Session) -> Bool {
        let now = CACurrentMediaTime()
        if let c = liveCache[s.id], c.updated == s.updated, now - c.at < 1.5 { return c.live }
        var live = true
        let lines = meta(s.id)
        if lines.count > 3, let pid = lines[3].split(separator: " ").first.flatMap({ pid_t($0) }),
           kill(pid, 0) != 0, errno != EPERM { live = false }
        if live, let t = lines.first, !t.isEmpty, let (interrupted, mtime) = Self.lastTurn(t),
           interrupted, mtime >= s.updated - 1 { live = false }
        liveCache[s.id] = (now, s.updated, live)
        return live
    }

    /// Whether the transcript's last message is "[Request interrupted by user...]", and when it was last written.
    private static func lastTurn(_ path: String) -> (Bool, Double)? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let mtime = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 65536 ? size - 65536 : 0)
        guard let data = try? h.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() {
            guard line.hasPrefix("{\"type\":\"user\"") || line.hasPrefix("{\"type\":\"assistant\"") else { continue }
            return (line.contains("[Request interrupted by user"), mtime)
        }
        return nil
    }
    var waiting: [Session] { effectiveScope.filter { $0.state == "waiting" } }
    var done: [Session] {
        let now = Date().timeIntervalSince1970
        return effectiveScope.filter { $0.state == "done" && now - $0.since < Self.doneHold }
    }

    private func computeMood() -> Mood {
        if !waiting.isEmpty { return .waiting }
        if !working.isEmpty { return .working }
        if !done.isEmpty { return .done }
        return .idle
    }

    // MARK: Details (shown when you tap the mascot)

    private let reader = TranscriptReader()
    private var detailCache: (at: Double, sid: String?, details: SessionDetails?, limits: Limits?)?

    /// The session the bar is currently about: the one driving the mood, else the most recent.
    var focusSession: Session? {
        let group: [Session]
        switch mood {
        case .waiting: group = waiting
        case .working: group = working
        case .done: group = done
        case .idle: group = effectiveScope
        }
        let pool = group.isEmpty ? effectiveScope : group
        // The Claude desktop app comes first: a terminal session only wins when no desktop session is in the running.
        let desktop = Settings.desktopFirst ? pool.filter { isDesktop($0.id) } : []
        return (desktop.isEmpty ? pool : desktop).max { $0.updated < $1.updated }
    }

    // MARK: Sessions the hooks can't see (cloud)

    /// A cloud session runs on Anthropic's servers, so no hook on this Mac ever hears about it. The only place it shows
    /// is the Claude window: while you're viewing one, its status row is what "working" means (the same row a local
    /// session shows), and its sidebar row says when it's waiting for you. From there it's treated like any session:
    /// working, needs you, done, ready.
    private var cloud = (title: "", state: "idle", since: 0.0, workStart: 0.0, mount: 0.0)
    private(set) var cloudActive = false

    private func cloudSession(_ now: Double) -> Session? {
        guard let title = DesktopSessions.shared.untrackedViewedTitle else {
            cloud = ("", "idle", 0, 0, 0)
            cloudActive = false
            return nil
        }
        if cloud.title != title { cloud = (title, "idle", 0, 0, 0) }
        let row = ClaudeAppText.shared
        if DesktopSessions.shared.awaitingInput {
            if cloud.state != "waiting" { cloud.state = "waiting"; cloud.since = now; if cloud.workStart == 0 { cloud.workStart = now } }
        } else if row.rowActive {
            // The row appears the moment you send the prompt, which is where the app's timer starts.
            if cloud.state != "working" { cloud.state = "working"; cloud.since = now; cloud.workStart = row.rowSince - 0.3; cloud.mount = row.rowSince }
        } else if cloud.state == "working" || cloud.state == "waiting" {
            cloud.state = "done"
            cloud.since = now
        } else if cloud.state == "done", now - cloud.since > Self.doneHold {
            cloud.state = "idle"
        }
        cloudActive = cloud.state == "working" || cloud.state == "waiting"
        var s = Session(id: "app:" + title, state: cloud.state, since: cloud.since, workStart: cloud.workStart, updated: now, tool: "")
        s.desc = row.text ?? "Thinking"
        s.descStart = cloud.workStart
        s.mount = cloud.mount
        s.turn = cloud.workStart
        return s
    }

    /// Sessions doing something right now or open and ready: the Claude app's own list (cloud sessions included)
    /// plus terminal sessions, which only the hooks know about.
    func activeSessionCount() -> Int {
        let now = Date().timeIntervalSince1970
        var n = ClaudeAppUsage.shared.usage?.active
            ?? sessions.filter { isDesktop($0.id) && ($0.state == "working" || $0.state == "waiting") && isLive($0) }.count
        if cloudActive { n += 1 }
        n += sessions.filter { !isDesktop($0.id) && isLive($0) && ($0.state == "working" || $0.state == "waiting" || now - $0.updated < 1800) }.count
        return n
    }

    private var desktopCache: [String: Bool] = [:]
    /// Is this session running in the Claude desktop app (as opposed to a terminal or an editor)?
    func isDesktop(_ sid: String) -> Bool {
        if sid.hasPrefix("app:") { return true }   // a session known only from the Claude window (cloud)
        if let c = desktopCache[sid] { return c }
        let l = meta(sid)
        guard l.count > 2 else { return false }   // not known yet: don't remember
        let d = l[2] == ClaudeApp.desktopBundleId
        desktopCache[sid] = d
        return d
    }

    func detailInfo() -> (SessionDetails?, Limits?) {
        let now = CACurrentMediaTime()
        let sid = focusSession?.id
        if let c = detailCache, now - c.at < 1, c.sid == sid { return (c.details, c.limits) }
        var d: SessionDetails?
        if let sid {
            let meta = Self.dir.deletingLastPathComponent().appendingPathComponent("meta/\(sid)")
            if let lines = (try? String(contentsOf: meta, encoding: .utf8))?.components(separatedBy: "\n"), lines.count > 1 {
                var info = reader.details(transcript: lines[0]) ?? SessionDetails()
                // Lines 5-6 come from the hook; a session last seen by an older hook only has its folder.
                info.project = lines.count > 5 ? lines[4] : (lines[1] as NSString).lastPathComponent
                info.branch = lines.count > 5 ? lines[5] : ""
                d = info
            }
        }
        var l: Limits?
        if let sid, let d { l = Limits.read(sessionId: sid, details: d) }
        detailCache = (now, sid, d, l)
        return (d, l)
    }

    // MARK: Jump to the session (tap)

    /// Brings the app running the focus session to the front (Terminal, iTerm, VS Code, Claude...).
    func activateFocusApp() {
        // Claude desktop app: open the session itself (claude://code/continue?session=<id>), not just the app.
        if let sid = focusSession?.id, meta(sid).count > 2, meta(sid)[2] == ClaudeApp.desktopBundleId,
           let local = DesktopSessions.shared.localId(cli: sid),
           let url = URL(string: "claude://code/continue?session=\(local)") {
            NSWorkspace.shared.open(url)
            restoreClaudeWindow()
            return
        }
        let app = focusApp()
        app?.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        if app?.bundleIdentifier == ClaudeApp.desktopBundleId { restoreClaudeWindow() }
    }

    /// Opening or activating the Claude app doesn't bring back a minimised window (or an unhidden app): do both.
    private func restoreClaudeWindow() {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.desktopBundleId).first else { return }
        if app.isHidden { app.unhide() }
        DispatchQueue.global(qos: .userInitiated).async {
            guard AXIsProcessTrusted() else { return }
            let el = AXUIElementCreateApplication(app.processIdentifier)
            var w: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &w)
            for win in (w as? [AXUIElement]) ?? [] {
                var m: CFTypeRef?
                AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &m)
                if (m as? Bool) == true { AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
            }
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }


    /// The hook's notes on a session: transcript, cwd, app, ancestor pids, project, branch, project commands.
    func meta(_ sid: String) -> [String] {
        let url = Self.dir.deletingLastPathComponent().appendingPathComponent("meta/\(sid)")
        return (try? String(contentsOf: url, encoding: .utf8))?.components(separatedBy: "\n") ?? []
    }

    /// The GUI app hosting a session: walk up from its first ancestor still alive, else its bundle id.
    private static func hostApp(_ lines: [String]) -> NSRunningApplication? {
        let pids = (lines.count > 3 ? lines[3] : "").split(separator: " ").compactMap { pid_t($0) }
        if let live = pids.first(where: { kill($0, 0) == 0 }), let app = guiApp(above: live) { return app }
        if lines.count > 2, !lines[2].isEmpty {
            return NSRunningApplication.runningApplications(withBundleIdentifier: lines[2]).first
        }
        return nil
    }

    func focusApp() -> NSRunningApplication? {
        if let sid = focusSession?.id, let app = Self.hostApp(meta(sid)) { return app }
        // No session info: fall back to the Claude desktop app if it's open.
        return NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.desktopBundleId).first
    }

    private var usageCache: (at: Double, usage: AccountUsage?)?
    /// Plan usage from the newest status line snapshot of any session (account-wide).
    func accountUsage() -> AccountUsage? {
        let now = CACurrentMediaTime()
        if let c = usageCache, now - c.at < 2 { return c.usage }
        let snap = AccountUsage.latest()
        var app: AccountUsage?
        if let a = ClaudeAppUsage.shared.usage {
            let t = Date().timeIntervalSince1970
            var u = AccountUsage(at: a.at)
            if let f = a.fiveHour, let r = a.fiveReset, r > t { u.fiveHour = f; u.fiveReset = r }
            if let w = a.week, let r = a.weekReset, r > t { u.week = w; u.weekReset = r }
            if u.fiveHour != nil || u.week != nil { app = u }
        }
        let u = [snap, app].compactMap { $0 }.max { $0.at < $1.at }
        usageCache = (now, u)
        return u
    }

    private static func guiApp(above pid: pid_t) -> NSRunningApplication? {
        var p = pid
        for _ in 0..<20 where p > 1 {
            if let app = NSRunningApplication(processIdentifier: p), app.activationPolicy == .regular { return app }
            p = parentPid(p)
        }
        return nil
    }

    private static func parentPid(_ pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    // MARK: Text for the bar

    func scene() -> Scene {
        let t = CACurrentMediaTime() - animStart
        let now = Date().timeIntervalSince1970
        let isPreview = preview != nil
        switch mood {
        case .idle:
            return Scene(mood: .idle, t: t, title: "Ready", subtitle: "Waiting for your prompt")
        case .waiting:
            let n = waiting.count
            return Scene(mood: .waiting, t: t, title: "Needs you",
                         subtitle: n > 1 ? "\(n) sessions are asking for permission" : "Claude is asking for permission")
        case .working:
            let dots = String(repeating: ".", count: Int(t * 2.5) % 4)
            let w = working.sorted { $0.updated > $1.updated }
            var sub: String
            if let s = w.first, !isPreview, !s.desc.isEmpty {
                let started = turnStart(s)
                // For a Claude app session the words are the app's own row, never the hook's idea of what's happening
                // (the app's row lags the hooks by a second or three, so mixing them shows the wrong step).
                let row = ClaudeAppText.shared
                let words: String
                if isDesktop(s.id) && AXIsProcessTrusted() && DesktopSessions.shared.viewed == s.id {
                    words = row.text ?? row.lastSeen(since: started - 1) ?? s.desc
                } else {
                    words = s.desc
                }
                var sc = Scene(mood: .working, t: t, title: words, subtitle: Self.duration(now - started), live: true)
                if s.mount > 0 { sc.shimmerT = Shimmer.tau(now: now, peak: s.mount + Shimmer.peakDelay) }
                return sc
            }
            if let s = w.first, !isPreview {
                sub = "\(Self.label(for: s.tool)) · \(Self.duration(now - s.workStart))"
                if w.count > 1 { sub += " · \(w.count) sessions" }
            } else {
                sub = "Editing files · \(Self.duration(t))"
            }
            // A new spinner verb every few seconds, starting somewhere different each prompt.
            let seed = Int(working.first?.workStart ?? 0) % SpinnerVerbs.all.count
            let verb = SpinnerVerbs.all[(seed + Int(t / 3.2) * 11) % SpinnerVerbs.all.count]  // 11 is coprime with the count, so every verb comes up
            return Scene(mood: .working, t: t, title: verb + dots, subtitle: sub)
        case .done:
            var sub = "All finished"
            if let s = done.max(by: { $0.since < $1.since }), !isPreview, s.workStart > 0, s.since > s.workStart {
                sub = "Finished in \(Self.duration(s.since - s.workStart))"
            }
            return Scene(mood: .done, t: t, title: "Done!", subtitle: sub)
        }
    }

    /// When the app's timer started: the moment you sent the prompt. The app records it in the session's own file
    /// (the on-screen seconds matched `now - latestUserFrameAt` exactly); the hook's notes are the fallback for
    /// sessions that aren't in the app, and until the app has written the new prompt's time.
    func turnStart(_ s: Session) -> Double {
        let hook = s.turn > 0 ? s.turn : s.descStart
        if let u = DesktopSessions.shared.userFrame(cli: s.id), u <= hook + 0.5, hook - u < 10 { return u }
        return s.turn > 0 ? s.turn - 0.08 : s.descStart
    }

    static func label(for tool: String) -> String {
        switch tool {
        case "": return "Thinking"
        case "Bash", "BashOutput", "KillShell": return "Running a command"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "Editing files"
        case "Read": return "Reading files"
        case "Grep", "Glob", "LS": return "Searching the code"
        case "WebFetch", "WebSearch": return "Browsing the web"
        case "Task", "Agent": return "Running a subagent"
        case "TodoWrite": return "Planning"
        default: return tool.hasPrefix("mcp__") ? "Using a tool" : tool
        }
    }

    static func duration(_ s: Double) -> String {
        let s = Int(max(0, s))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

// MARK: - Spinner verbs (the playful words Claude Code shows while it works)

enum SpinnerVerbs {
    // Only words of similar width (about 65-86 pt at the title font), so the subtitle column
    // stays tight: no gap left by one very long word, no tiny ones that look lost.
    static let all = [
        "Forging", "Herding", "Stewing", "Brewing", "Ideating", "Crafting", "Honking",
        "Hustling", "Whirring", "Thinking", "Clauding", "Doodling", "Noodling", "Hatching",
        "Finagling", "Churning", "Shucking", "Puttering", "Tinkering", "Moseying", "Conjuring",
        "Mustering", "Wrangling", "Pondering", "Crunching", "Cogitating", "Marinating", "Simmering",
    ]
}

// MARK: - Views

final class MascotView: NSView {
    /// `content`: the words or the details (a page). `stage`: the mascot alone, fixed at the left while pages slide.
    /// `tray`: the mascot on the minimised button.
    enum Mode { case content, stage, tray }
    /// Width of the mascot block on the left of the bar; the pages start after it.
    static let leftBlock: CGFloat = 69

    let model: StatusModel
    let mode: Mode
    var onTap: (() -> Void)?
    var onLongPress: (() -> Void)?
    private var swallowTap = false
    /// Content only: show model / context / usage instead of the status text.
    var detailsUntil: Double = 0
    var showingDetails: Bool { mode == .content && CACurrentMediaTime() < detailsUntil }
    func toggleDetails() { detailsUntil = showingDetails ? 0 : CACurrentMediaTime() + 15 }

    private static func size(_ m: Mode) -> NSSize {
        switch m {
        case .tray: return NSSize(width: 46, height: 30)
        case .stage: return NSSize(width: fullWidth, height: 30)
        case .content: return NSSize(width: fullWidth - leftBlock, height: 30)
        }
    }

    init(model: StatusModel, mode: Mode) {
        self.model = model
        self.mode = mode
        super.init(frame: NSRect(origin: .zero, size: Self.size(mode)))
        wantsLayer = true
        guard mode != .stage else { return }
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped))
        tap.allowedTouchTypes = .direct
        addGestureRecognizer(tap)
        let hold = NSPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.allowedTouchTypes = .direct
        hold.minimumPressDuration = 0.45
        addGestureRecognizer(hold)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Room for the Claude section. The Control Strip starts about 698 pt in on the 13" Touch Bar, so this keeps
    /// clear of it; the 15"/16" has a little less to spare. Override with
    /// `defaults write com.touchbarclaude.app pageWidth -float <pt>`.
    static let fullWidth: CGFloat = {
        if let w = UserDefaults.standard.object(forKey: "pageWidth") as? Double, w >= 300 { return CGFloat(w) }
        return smallTouchBar ? 685 : 645
    }()

    /// 13-inch MacBook Pros with a Touch Bar (2016-2022).
    static var smallTouchBar: Bool {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        let model = String(cString: buf)
        return ["MacBookPro13,2", "MacBookPro13,1", "MacBookPro14,2", "MacBookPro15,2", "MacBookPro15,4",
                "MacBookPro16,2", "MacBookPro16,3", "MacBookPro17,1", "Mac14,7"].contains(model)
    }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { Self.size(mode) }
    /// The stage sits over the pages and lets every touch through to them.
    override func hitTest(_ point: NSPoint) -> NSView? { mode == .stage ? nil : super.hitTest(point) }

    @objc private func tapped() {
        if swallowTap { swallowTap = false; return }   // the finger-up that ended a long press
        onTap?()
    }

    @objc private func held(_ g: NSPressGestureRecognizer) {
        guard g.state == .began else { return }
        swallowTap = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.swallowTap = false }
        onLongPress?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        switch mode {
        case .tray:
            Renderer.draw(c, bounds: bounds, scene: model.scene(), compact: true, withText: false, centered: true)
        case .stage:
            Renderer.draw(c, bounds: bounds, scene: model.scene(), compact: false, withText: false)
        case .content:
            if showingDetails {
                let (d, l) = model.detailInfo()
                DetailsRenderer.draw(c, bounds: bounds, details: d, limits: l, leading: 4)
            } else {
                Renderer.draw(c, bounds: bounds, scene: model.scene(), compact: false, withMascot: false)
            }
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate, NSGestureRecognizerDelegate {
    let model = StatusModel()
    let trayId = NSTouchBarItem.Identifier("com.touchbarclaude.tray")
    let mainId = NSTouchBarItem.Identifier("com.touchbarclaude.main")
    let escId = NSTouchBarItem.Identifier("com.touchbarclaude.esc")
    var bar: NSTouchBar!
    var trayView: MascotView!
    var fullView: MascotView!
    var stageView: MascotView!
    var statusItem: NSStatusItem!

    // Two pages, flipped by swiping: Claude (status) and usage.
    enum Page: Int { case status, stats }
    private(set) var page: Page = .status
    let pageHost = NSView()
    let contentHost = NSView()   // clips the pages as they slide
    let fullHost = NSView(), statsHost = NSView()
    private var transitionToken = 0
    private var transitionUntil = 0.0
    let today = TodayStats()
    var statsView: StatsView!

    var timer: Timer?
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    /// Bring the bar back on every status change, Ready included. Closing it with ✕ (or Hide)
    /// still works: it stays closed until Claude's status next changes.
    var keepShowing: Bool {
        get { UserDefaults.standard.object(forKey: "keepShowing") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepShowing") }
    }
    let keepItem = NSMenuItem(title: "Keep on Touch Bar", action: nil, keyEquivalent: "")
    let autoItem = NSMenuItem(title: "Pop up when status changes", action: nil, keyEquivalent: "")
    let onlyItem = NSMenuItem(title: "Only while Claude is running", action: nil, keyEquivalent: "")
    let loginItem = NSMenuItem(title: "Start at login", action: nil, keyEquivalent: "")
    let axItem = NSMenuItem(title: "Accessibility", action: nil, keyEquivalent: "")
    /// While any screenshot UI is on screen (⌘⇧3 thumbnail, ⌘⇧4 crosshair, ⌘⇧5 toolbar, ⌘⇧6),
    /// the bar steps aside so the Touch Bar shows the screenshot controls (Cancel, Options...).
    private var steppedAside = false
    private var lastScreenshotCheck = 0.0
    private static let screenshotApps: Set<String> = ["com.apple.screencaptureui", "com.apple.screencapture", "com.apple.Screenshot"]

    /// Checks window owners only (no window titles or contents, so no Screen Recording permission).
    private static func screenshotOnScreen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { w in
            let name = (w[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            if name.contains("screencapture") || name == "screenshot" { return true }
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t else { return false }
            return screenshotApps.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
        }
    }

    private func checkScreenshot() {
        let now = CACurrentMediaTime()
        guard now - lastScreenshotCheck > 1.0 else { return }
        lastScreenshotCheck = now
        let on = Self.screenshotOnScreen()
        if on, !steppedAside {
            steppedAside = true
            barShowing = false
            PrivateTouchBar.minimize(bar)
        } else if !on, steppedAside {
            steppedAside = false
            if keepShowing { showBar() }
        }
    }

    var autoShow: Bool {
        get { UserDefaults.standard.object(forKey: "autoShow") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoShow") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let titleFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
        Renderer.workingTitleWidth = SpinnerVerbs.all
            .map { NSAttributedString(string: $0 + "...", attributes: [.font: titleFont]).size().width }
            .max() ?? 82
        fullView = MascotView(model: model, mode: .content)
        stageView = MascotView(model: model, mode: .stage)
        trayView = MascotView(model: model, mode: .tray)
        trayView.widthAnchor.constraint(equalToConstant: 46).isActive = true
        // Tap: jump to the app running Claude. Long-press: model / context / usage details.
        trayView.onTap = { [weak self] in self?.showBar() }
        trayView.onLongPress = { [weak self] in
            self?.showBar()
            self?.setPage(.status)
            self?.fullView.detailsUntil = CACurrentMediaTime() + 15
        }
        fullView.onTap = { [weak self] in
            guard let self else { return }
            // Taps 2 and 3 only count towards minimising.
            if !self.registerTap(), Settings.tapOpens { self.model.activateFocusApp() }
        }
        fullView.onLongPress = { [weak self] in self?.fullView.toggleDetails() }
        setupPages()

        bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [mainId]
        bar.escapeKeyReplacementItemIdentifier = escId   // takes the ✕'s place with nothing

        let tray = NSCustomTouchBarItem(identifier: trayId)
        tray.view = trayView
        PrivateTouchBar.addSystemTrayItem(tray)
        PrivateTouchBar.setControlStripPresence(trayId, true)
        PrivateTouchBar.showCloseBox(false)   // no ✕: hide the bar from the menu bar icon instead

        setupMenuBar()

        model.onMoodChange = { [weak self] m in
            guard let self, !self.steppedAside else { return }
            if self.keepShowing || (self.autoShow && m != .idle) { self.showBar() }
            if m == .waiting { self.setPage(.status, animated: true) }   // Claude needs you: show that, whatever page is up
        }
        model.tick()
        if onlyWithClaude && !ClaudePresence.isRunning() {
            sleep()   // started at login with no Claude around: stay out of sight until one starts
        } else {
            startAnimating()
            showBar()
        }
        ClaudeAppEvents.shared.start()
        watchForClaude()
    }

    // MARK: Only while Claude is running

    /// Show the bar, the Control Strip mascot and the menu bar icon only while the Claude app or
    /// Claude Code in a terminal is running. Otherwise everything is hidden and the animation stops.
    var onlyWithClaude: Bool {
        get { UserDefaults.standard.object(forKey: "onlyWithClaude") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "onlyWithClaude") }
    }
    private(set) var asleep = false
    private var goneSince: Double?
    private var presenceTimer: Timer?

    private func watchForClaude() {
        // The Claude app opening or quitting is announced; Claude Code in a terminal is checked every 2 s.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == ClaudeApp.desktopBundleId { self?.checkForClaude() }
            }
        }
        presenceTimer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.checkForClaude() }
        RunLoop.main.add(presenceTimer!, forMode: .common)
    }

    private func checkForClaude() {
        if !onlyWithClaude || ClaudePresence.isRunning() {
            goneSince = nil
            if asleep { wake() }
        } else if !asleep {
            // Wait a moment first, so quitting and restarting Claude doesn't make the bar flicker.
            let now = CACurrentMediaTime()
            if let since = goneSince, now - since >= 3 { sleep() } else if goneSince == nil { goneSince = now }
        }
    }

    private func sleep() {
        asleep = true
        goneSince = nil
        PrivateTouchBar.minimize(bar)
        PrivateTouchBar.setControlStripPresence(trayId, false)
        statusItem.isVisible = false
        timer?.invalidate()
        timer = nil
    }

    private func wake() {
        asleep = false
        setPage(startPage())
        PrivateTouchBar.setControlStripPresence(trayId, true)
        statusItem.isVisible = true
        model.tick()
        startAnimating()
        showBar()
    }

    private func startAnimating() {
        guard timer == nil else { return }
        timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.frame() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    @objc private func toggleOnlyWithClaude(_ sender: NSMenuItem) {
        onlyWithClaude.toggle()
        sender.state = onlyWithClaude ? .on : .off
        checkForClaude()
    }

    private var frameCount = 0
    private func frame() {
        // 60 frames a second while words or pages are moving (the Touch Bar's own rate), 30 the rest of the time.
        frameCount += 1
        let moving = TextMorph.isMoving || CACurrentMediaTime() < transitionUntil
        if !moving && frameCount % 2 == 1 { return }
        model.tick()
        checkScreenshot()
        if page == .stats || CACurrentMediaTime() < transitionUntil {
            ClaudeAppUsage.shared.poll()
            today.refresh(ifOlderThan: 15)
        }
        // Both pages redraw while one is sliding over the other.
        if page == .status || CACurrentMediaTime() < transitionUntil { fullView.needsDisplay = true }
        if page == .stats || CACurrentMediaTime() < transitionUntil { statsView.needsDisplay = true }
        stageView.needsDisplay = true
        if !barShowing { trayView.needsDisplay = true }   // the minimised button isn't visible while the bar is up
    }

    // MARK: Pages

    private func setupPages() {
        statsView = StatsView(model: model, today: today)
        pageHost.translatesAutoresizingMaskIntoConstraints = false
        pageHost.widthAnchor.constraint(equalToConstant: MascotView.fullWidth).isActive = true
        pageHost.heightAnchor.constraint(equalToConstant: 30).isActive = true

        func fill(_ v: NSView, _ parent: NSView, leading: CGFloat = 0) {
            v.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: leading),
                v.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
                v.topAnchor.constraint(equalTo: parent.topAnchor),
                v.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
            ])
        }
        // The pages live right of the mascot block, clipped so they slide under its edge; the mascot stays put.
        contentHost.wantsLayer = true
        contentHost.layer?.masksToBounds = true
        fill(contentHost, pageHost, leading: MascotView.leftBlock)
        for (host, view) in [(fullHost, fullView!), (statsHost, statsView!)] as [(NSView, NSView)] {
            host.wantsLayer = true
            fill(host, contentHost)
            fill(view, host)
        }
        fill(stageView, pageHost)   // on top, touch-transparent

        // Swipe either way to flip between Claude and usage. Triple tap hides the bar.
        let swipe = NSPanGestureRecognizer(target: self, action: #selector(swiped(_:)))
        swipe.allowedTouchTypes = .direct
        swipe.delegate = self
        pageHost.addGestureRecognizer(swipe)
        let statsTap = NSClickGestureRecognizer(target: self, action: #selector(statsTapped))
        statsTap.allowedTouchTypes = .direct
        statsView.addGestureRecognizer(statsTap)
        setPage(startPage())
    }

    private func startPage() -> Page {
        switch Settings.startPage {
        case 1: return .stats
        case 2: return Page(rawValue: Settings.lastPage) ?? .status
        default: return .status
        }
    }

    /// `direction`: 1 when the content moves left (the new page arrives from the right), -1 the other way.
    func setPage(_ p: Page, animated: Bool = false, direction: CGFloat = 1) {
        let old = page
        page = p
        Settings.lastPage = p.rawValue
        let incoming = p == .status ? fullHost : statsHost
        let outgoing = p == .status ? statsHost : fullHost
        transitionToken += 1
        let token = transitionToken
        if animated && old != p {
            incoming.isHidden = false
            outgoing.isHidden = false
            slide(incoming, from: direction * 52, to: 0, fromAlpha: 0, toAlpha: 1)
            slide(outgoing, from: 0, to: -direction * 52, fromAlpha: 1, toAlpha: 0)
            transitionUntil = CACurrentMediaTime() + 0.4
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { [weak self] in
                guard let self, token == self.transitionToken else { return }
                outgoing.isHidden = true
                self.resetLayer(outgoing)
            }
        } else {
            incoming.isHidden = false
            outgoing.isHidden = true
            resetLayer(incoming)
            resetLayer(outgoing)
        }
        if p == .stats { today.refresh(ifOlderThan: 5) }
    }

    private func resetLayer(_ v: NSView) {
        guard let l = v.layer else { return }
        l.removeAllAnimations()
        l.transform = CATransform3DIdentity
        l.opacity = 1
    }

    /// A page gliding sideways while it fades, like the Claude app's own transitions.
    private func slide(_ v: NSView, from: CGFloat, to: CGFloat, fromAlpha: Float, toAlpha: Float) {
        guard let l = v.layer else { return }
        l.removeAllAnimations()
        l.transform = CATransform3DMakeTranslation(to, 0, 0)
        l.opacity = toAlpha
        let move = CABasicAnimation(keyPath: "transform.translation.x")
        move.fromValue = from
        move.toValue = to
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromAlpha
        fade.toValue = toAlpha
        for a in [move, fade] {
            a.duration = 0.3
            a.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.8, 0.3, 1)
            l.add(a, forKey: a.keyPath)
        }
    }

    @objc private func swiped(_ g: NSPanGestureRecognizer) {
        guard g.state == .ended else { return }
        let dx = g.translation(in: pageHost).x
        if abs(dx) > 30 { setPage(page == .status ? .stats : .status, animated: true, direction: dx < 0 ? 1 : -1) }
    }

    // Three quick taps minimise the bar. Counted by hand so a single tap never has to wait to see if more follow.
    private var tapTimes: [Double] = []
    /// Returns true if this tap is the 2nd or 3rd of a quick run.
    @discardableResult
    func registerTap() -> Bool {
        let now = CACurrentMediaTime()
        tapTimes = tapTimes.filter { now - $0 < 0.9 } + [now]
        if tapTimes.count >= 3 {
            tapTimes = []
            if Settings.tripleTapHides { hideBar() }
            return Settings.tripleTapHides
        }
        return tapTimes.count >= 2
    }
    @objc private func statsTapped() { registerTap() }

    // A swipe must not also count as a tap on the mascot.
    func gestureRecognizer(_ g: NSGestureRecognizer, shouldBeRequiredToFailBy other: NSGestureRecognizer) -> Bool {
        other is NSClickGestureRecognizer
    }

    private var barShowing = false

    @objc func showBar() {
        barShowing = true
        guard !asleep else { return }
        PrivateTouchBar.showCloseBox(false)
        PrivateTouchBar.present(bar, trayId: trayId)
        PrivateTouchBar.showCloseBox(false)
    }
    @objc func hideBar() { barShowing = false; PrivateTouchBar.minimize(bar) }

    @objc private func toggleKeep(_ sender: NSMenuItem) {
        keepShowing.toggle()
        sender.state = keepShowing ? .on : .off
        if keepShowing { showBar() }
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: id)
        switch id {
        case mainId: item.view = pageHost
        case escId:
            let v = NSView(frame: .zero)
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: 1).isActive = true
            item.view = v
        default: return nil
        }
        return item
    }

    // MARK: Menu bar

    // MARK: Settings menu

    private var menuRefreshers: [() -> Void] = []

    private func header(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        let it = NSMenuItem(title: title.uppercased(), action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    /// A tick-box item for a setting kept in UserDefaults.
    private func toggle(_ title: String, key: String, default fallback: Bool, tip: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: #selector(toggleSetting(_:)), keyEquivalent: "")
        it.target = self
        it.toolTip = tip
        it.representedObject = ["key": key, "default": fallback] as NSDictionary
        menuRefreshers.append { it.state = (UserDefaults.standard.object(forKey: key) as? Bool ?? fallback) ? .on : .off }
        return it
    }

    /// A submenu of exclusive choices for a number kept in UserDefaults.
    private func choices(_ title: String, key: String, options: [(String, Int)], tip: String) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.toolTip = tip
        let sub = NSMenu()
        var items: [(NSMenuItem, Int)] = []
        for (name, value) in options {
            let it = sub.addItem(withTitle: name, action: #selector(chooseSetting(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = ["key": key, "value": value] as NSDictionary
            items.append((it, value))
        }
        parent.submenu = sub
        menuRefreshers.append { for (it, v) in items { it.state = UserDefaults.standard.integer(forKey: key) == v ? .on : .off } }
        return parent
    }

    private func action(_ title: String, _ sel: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        it.target = self
        return it
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true   // macOS remembers it hidden from the last time Claude wasn't running
        statusItem.button?.image = Self.menuIcon()
        let menu = NSMenu()
        menu.delegate = self
        menuRefreshers = []

        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(action("Show on Touch Bar", #selector(showBar)))
        menu.addItem(action("Hide from Touch Bar", #selector(hideBar)))

        menu.addItem(.separator())
        menu.addItem(header("Touch Bar"))
        keepItem.action = #selector(toggleKeep(_:))
        keepItem.target = self
        keepItem.toolTip = "Bring the bar back on every status change, Ready included"
        menu.addItem(keepItem)
        autoItem.action = #selector(toggleAuto(_:))
        autoItem.target = self
        autoItem.toolTip = "Slide the bar up when Claude starts working, needs you, or finishes"
        menu.addItem(autoItem)
        onlyItem.action = #selector(toggleOnlyWithClaude(_:))
        onlyItem.target = self
        onlyItem.toolTip = "Leave the Touch Bar alone while Claude isn't running"
        menu.addItem(onlyItem)
        loginItem.action = #selector(toggleLogin(_:))
        loginItem.target = self
        loginItem.toolTip = "Start Touchbar Claude when you log in"
        menu.addItem(loginItem)

        menu.addItem(.separator())
        menu.addItem(header("Claude page"))
        menu.addItem(toggle("Shine on the status words", key: "shine", default: true, tip: "The highlight sweeping over what Claude is doing, as in the Claude app"))
        menu.addItem(toggle("Loading animation", key: "spinner", default: true, tip: "The Claude app's four-dot animation beside the words"))
        menu.addItem(toggle("Tap opens the session", key: "tapOpens", default: true, tip: "Tapping the Claude section jumps to the session in the Claude app"))
        menu.addItem(toggle("Triple-tap hides the bar", key: "tripleTapHides", default: true, tip: "Three quick taps minimise it"))

        menu.addItem(.separator())
        menu.addItem(header("Usage page"))
        menu.addItem(toggle("Show tokens today", key: "showTokens", default: true, tip: "Tokens used across every session since midnight"))
        menu.addItem(toggle("Show active sessions", key: "showSessions", default: true, tip: "Sessions running or waiting for you: the Claude app's (cloud ones too) and Terminal's"))
        menu.addItem(choices("Context window", key: "contextWindow", options: [("Work it out from the model", 0), ("200K", 200_000), ("1M", 1_000_000)],
                             tip: "What the context figure is measured against (459k/1M)"))
        menu.addItem(choices("Open on", key: "startPage", options: [("Claude", 0), ("Usage", 1), ("Wherever I left it", 2)],
                             tip: "Which page the bar starts on"))
        menu.addItem(action("Refresh usage now", #selector(refreshUsage)))

        menu.addItem(.separator())
        menu.addItem(header("Sources"))
        menu.addItem(toggle("Follow the session I'm viewing", key: "followViewed", default: true, tip: "The Claude page shows the session you last opened in the Claude app, and changes as you switch"))
        menu.addItem(toggle("Claude desktop app first", key: "desktopFirst", default: true, tip: "When the app and a Terminal session are both busy, follow the app"))
        axItem.target = self
        menu.addItem(axItem)

        menu.addItem(.separator())
        let previewMenu = NSMenu()
        for (title, m) in [("Idle", Mood.idle), ("Building", .working), ("Needs you", .waiting), ("Done + flag", .done)] {
            let it = previewMenu.addItem(withTitle: title, action: #selector(preview(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = m.rawValue
        }
        let p = menu.addItem(withTitle: "Preview animation", action: nil, keyEquivalent: "")
        menu.setSubmenu(previewMenu, for: p)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Touchbar Claude", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        let s = model.scene()
        statusLine.title = "\(s.title.trimmingCharacters(in: CharacterSet(charactersIn: "."))) — \(s.subtitle)"
        keepItem.state = keepShowing ? .on : .off
        autoItem.state = autoShow ? .on : .off
        onlyItem.state = onlyWithClaude ? .on : .off
        loginItem.state = startsAtLogin ? .on : .off
        for r in menuRefreshers { r() }
        if AXIsProcessTrusted() {
            axItem.title = "Accessibility: allowed ✓"
            axItem.action = nil
            axItem.isEnabled = false
        } else {
            axItem.title = "Allow Accessibility to read the Claude app…"
            axItem.action = #selector(openAccessibilitySettings)
            axItem.isEnabled = true
        }
    }

    @objc private func toggleSetting(_ sender: NSMenuItem) {
        guard let spec = sender.representedObject as? NSDictionary, let key = spec["key"] as? String,
              let fallback = spec["default"] as? Bool else { return }
        sender.state = Settings.flip(key, default: fallback) ? .on : .off
    }

    @objc private func chooseSetting(_ sender: NSMenuItem) {
        guard let spec = sender.representedObject as? NSDictionary, let key = spec["key"] as? String,
              let value = spec["value"] as? Int else { return }
        Settings.set(value, for: key)
        if key == "startPage" || key == "contextWindow" { statsView.needsDisplay = true }
    }

    @objc private func refreshUsage() {
        ClaudeAppUsage.shared.refreshNow()
        setPage(.stats, animated: true)
    }

    @objc private func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    // Start at login: the same LaunchAgent install.sh --login sets up. Turning it on or off takes effect at the
    // next login; the app that's running now isn't touched.
    private var agentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/com.touchbarclaude.app.plist")
    }
    var startsAtLogin: Bool { FileManager.default.fileExists(atPath: agentURL.path) }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        if startsAtLogin {
            try? FileManager.default.removeItem(at: agentURL)
        } else if let exe = Bundle.main.executablePath {
            let plist: [String: Any] = ["Label": "com.touchbarclaude.app", "ProgramArguments": [exe], "RunAtLoad": true]
            try? FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            (plist as NSDictionary).write(to: agentURL, atomically: true)
        }
        sender.state = startsAtLogin ? .on : .off
    }

    @objc private func toggleAuto(_ sender: NSMenuItem) {
        autoShow.toggle()
        sender.state = autoShow ? .on : .off
    }

    @objc private func preview(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = Mood(rawValue: raw) else { return }
        showBar()
        setPage(.status)
        model.startPreview(m)
    }

    private static func menuIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 26, height: 18), flipped: true) { r in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            Renderer.draw(c, bounds: r.insetBy(dx: 0, dy: 0), scene: Scene(mood: .idle, t: 0, title: "", subtitle: ""), compact: true)
            return true
        }
        return img
    }
}

// `TouchbarClaude --version` style CLI flags are not needed; just run the app.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
