import Cocoa
import ApplicationServices
import QuartzCore

/// What the Claude desktop app itself knows about its sessions, read from its own session files
/// (`~/Library/Application Support/Claude/claude-code-sessions/**/local_*.json`):
/// - which session you're viewing (the one it last focused), so the bar can follow you from session to session;
/// - when you sent the latest prompt, which is where the app's own timer starts counting.
final class DesktopSessions {
    static let shared = DesktopSessions()

    private struct Entry {
        var url: URL
        var localId: String
        var title: String
        var focused: Double   // ms
    }

    private let queue = DispatchQueue(label: "touchbarclaude.desktopsessions", qos: .utility)
    private let lock = NSLock()
    private var busy = false
    private var lastScan = 0.0

    // Guarded by `lock`.
    private var entries: [String: Entry] = [:]                       // by Claude Code session id
    private var viewedCli: String?      // from the files
    private var viewedNow: String?      // the answer to give: the window's if it spoke recently, else the files'
    private var frames: [String: (stamp: Date, at: Double?)] = [:]   // latestUserFrameAt, by Claude Code session id
    private var wanted: Set<String> = []
    // The row the Claude window has open right now ("aria-current=page"), read while the window is in front.
    private let axQueue = DispatchQueue(label: "touchbarclaude.desktopsessions.ax", qos: .utility)
    private var axBusy = false
    private var lastAX = 0.0
    private var axTitle: (title: String, at: Double)?      // the open session's title, from the window's page title
    private var axNilSince = 0.0                           // when reads started finding no session page
    private var axAwaiting = false                         // its sidebar row says "Awaiting input"
    private var untrackedNow: String?                      // set when that session isn't one the app's files know (cloud)
    private var axPid: pid_t = 0

    private static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")

    /// Call every tick: looks again at most once a second.
    func poll() {
        let now = CACurrentMediaTime()
        lock.lock()
        recompute()
        let go = !busy && now - lastScan >= 1
        if go { busy = true; lastScan = now }
        lock.unlock()
        guard go else { return }
        queue.async { [weak self] in
            self?.scan()
            self?.lock.lock(); self?.busy = false; self?.lock.unlock()
        }
    }

    /// The Claude Code session id of the session you last viewed in the Claude app.
    /// The app announced that the window now shows the session titled `title` (see ClaudeAppEvents).
    func viewedTitleChanged(_ title: String) {
        // The page that announced it may be a hidden one, so don't trust its title: look at the window.
        axQueue.async { [weak self] in
            guard let self else { return }
            let (t, awaiting) = self.readView()
            self.lock.lock()
            self.apply(t, awaiting)
            self.recompute()
            self.lock.unlock()
            TextMorph.kick()
        }
    }

    /// When you last viewed this session (ms since 1970), per the app's files.
    func focusedAt(cli: String) -> Double? { lock.lock(); defer { lock.unlock() }; return entries[cli]?.focused }

    /// The window answers at once; the file only after the app has written it, a second or three later.
    /// For a session the files don't know about (a cloud session) this is "app:<title>": the bar tracks those from
    /// the window alone.
    var viewed: String? { lock.lock(); defer { lock.unlock() }; return viewedNow }

    /// The title of the open session when it isn't one the app's files know (a cloud session), else nil.
    var untrackedViewedTitle: String? { lock.lock(); defer { lock.unlock() }; return untrackedNow }

    /// The open session's sidebar row says it's waiting for you.
    var awaitingInput: Bool { lock.lock(); defer { lock.unlock() }; return axAwaiting }

    /// What a read of the window means. No session page found is how the window looks between pages as much as when
    /// you've left the sessions (settings, plugins), so only believe it if it lasts.
    private func apply(_ title: String?, _ awaiting: Bool) {   // `lock` held
        let now = CACurrentMediaTime()
        if let title {
            axTitle = (title, now)
            axNilSince = 0
        } else if axTitle != nil {
            if axNilSince == 0 { axNilSince = now } else if now - axNilSince > 1.2 { axTitle = nil }
        }
        axAwaiting = awaiting
    }

    private func recompute() {   // `lock` held
        if let a = axTitle {
            // The window's page title holds until the window says otherwise (it doesn't go stale).
            if let cli = match(a.title) { viewedNow = cli; untrackedNow = nil }
            else { viewedNow = "app:" + a.title; untrackedNow = a.title }
        } else {
            viewedNow = viewedCli
            untrackedNow = nil
        }
    }

    private static func normal(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// The tracked session with exactly this title (the most recently viewed if several). Call with `lock` held.
    private func match(_ title: String) -> String? {
        let t = Self.normal(title)
        var best: (cli: String, focused: Double)?
        for (cli, e) in entries where !e.title.isEmpty && Self.normal(e.title) == t {
            if best == nil || e.focused > best!.focused { best = (cli, e.focused) }
        }
        return best?.cli
    }

    /// Call every tick while it matters: reads the Claude window's open row, only while that window is in front
    /// (that's when you can switch sessions in it) and at most twice a second.
    func pollView() {
        lock.lock(); let unknown = axTitle == nil; lock.unlock()
        // While the window is in front (that's when you can switch session); and once at the start, to learn where we are.
        guard unknown || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ClaudeApp.desktopBundleId else { return }
        let now = CACurrentMediaTime()
        lock.lock()
        let go = !axBusy && now - lastAX >= (unknown ? 2.0 : 0.6)
        if go { axBusy = true; lastAX = now }
        lock.unlock()
        guard go else { return }
        axQueue.async { [weak self] in
            guard let self else { return }
            let (title, awaiting) = self.readView()
            self.lock.lock()
            self.apply(title, awaiting)
            self.recompute()
            self.axBusy = false
            self.lock.unlock()
        }
    }

    // Runs on `axQueue`.
    private var cachedLink: AXUIElement?
    private var axApp: AXUIElement?
    private var axAppChecked = 0.0

    /// The open session's title (from the window's page title, "<title> - Claude Code") and whether its sidebar row
    /// says "Awaiting input".
    private func readView() -> (String?, Bool) {
        guard AXIsProcessTrusted() else { return (nil, false) }
        let now = CACurrentMediaTime()
        if axApp == nil || now - axAppChecked > 3 {   // is the app still the same process?
            axAppChecked = now
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.desktopBundleId).first else { axApp = nil; return (nil, false) }
            if axPid != app.processIdentifier || axApp == nil {
                let el = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                axApp = el
                axPid = app.processIdentifier
                cachedLink = nil
            }
        }
        guard let el = axApp else { return (nil, false) }
        func str(_ e: AXUIElement, _ a: String) -> String { var v: CFTypeRef?; AXUIElementCopyAttributeValue(e, a as CFString, &v); return v as? String ?? "" }
        let suffix = " - Claude Code"
        var windows: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &windows)
        let wins = (windows as? [AXUIElement]) ?? []

        // The open sidebar row ("Name", "Name Running", "Name Awaiting input Cloud", ...).
        var rowTitle = ""
        if let link = cachedLink, str(link, "AXARIACurrent") == "page" { rowTitle = str(link, kAXTitleAttribute) }
        else {
            cachedLink = nil
            func walk(_ e: AXUIElement, _ d: Int) -> AXUIElement? {
                if d > 60 { return nil }
                if str(e, kAXRoleAttribute) == "AXLink" { return str(e, "AXARIACurrent") == "page" ? e : nil }
                var k: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &k)
                for c in (k as? [AXUIElement]) ?? [] { if let r = walk(c, d + 1) { return r } }
                return nil
            }
            for win in wins { if let link = walk(win, 0) { cachedLink = link; rowTitle = str(link, kAXTitleAttribute); break } }
        }

        // The window keeps a page for each session you've opened, hidden ones included, each titled
        // "<session> - Claude Code". The open one is the one the open sidebar row starts with.
        var pages: [String] = []
        func findPages(_ e: AXUIElement, _ d: Int) {
            if d > 16 { return }
            if str(e, kAXRoleAttribute) == "AXWebArea" {
                let t = str(e, kAXTitleAttribute)
                if t.hasSuffix(suffix) { pages.append(String(t.dropLast(suffix.count))) }
                return
            }
            var k: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &k)
            for c in (k as? [AXUIElement]) ?? [] { findPages(c, d + 1) }
        }
        for win in wins { findPages(win, 0) }
        // Only a session page counts. On any other page (settings, plugins, a chat) no session is open, so nothing
        // is made up from the sidebar.
        let title = pages.filter { !$0.isEmpty && (rowTitle == $0 || rowTitle.hasPrefix($0 + " ")) }.max { $0.count < $1.count }
        return (title, rowTitle.contains("Awaiting input"))
    }

    /// The app's own id ("local_...") for a Claude Code session id.
    func localId(cli: String) -> String? { lock.lock(); defer { lock.unlock() }; return entries[cli]?.localId }

    /// Seconds since the epoch at which you sent the latest prompt in this session, per the app.
    func userFrame(cli: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        wanted.insert(cli)
        return frames[cli]?.at
    }

    // MARK: Scanning (runs on `queue`)

    private struct Header { var cli: String; var entry: Entry }
    private struct Seen { var stamp: Date; var header: Header? }
    private var seen: [String: Seen] = [:]   // by path: files that haven't changed aren't read again

    private func scan() {
        guard let en = FileManager.default.enumerator(at: Self.root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                      options: [.skipsHiddenFiles]) else { return }
        var found: [String: Entry] = [:]
        var best: (cli: String, at: Double)?
        var paths = Set<String>()
        for case let url as URL in en where url.pathExtension == "json" && url.lastPathComponent.hasPrefix("local_") {
            paths.insert(url.path)
            let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            var header: Header?
            if let known = seen[url.path], known.stamp == stamp {
                header = known.header
            } else {
                header = Self.readHeader(url)
                seen[url.path] = Seen(stamp: stamp, header: header)
            }
            guard let h = header else { continue }
            found[h.cli] = h.entry
            if h.entry.focused > (best?.at ?? 0) { best = (h.cli, h.entry.focused) }
        }
        seen = seen.filter { paths.contains($0.key) }
        lock.lock()
        entries = found
        viewedCli = best?.cli ?? viewedCli
        recompute()
        let want = wanted.union(best.map { [$0.cli] } ?? [])
        lock.unlock()

        // Prompt times: only for the sessions asked about, and only when their file changed.
        for cli in want {
            guard let e = found[cli],
                  let stamp = (try? e.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
            lock.lock(); let known = frames[cli]?.stamp; lock.unlock()
            if known == stamp { continue }
            guard let data = try? Data(contentsOf: e.url, options: .mappedIfSafe) else { continue }
            let at = Self.number(after: "\"latestUserFrameAt\":", in: data).map { $0 / 1000 }
            lock.lock(); frames[cli] = (stamp, at); lock.unlock()
        }
    }

    /// The ids, focus time and title that open a session file (the rest of it is large and not needed).
    private static func readHeader(_ url: URL) -> Header? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        let head = (try? h.read(upToCount: 12288)) ?? Data()
        try? h.close()
        if head.range(of: Data("\"isArchived\":true".utf8)) != nil { return nil }
        guard let cli = string(after: "\"cliSessionId\":\"", until: 36, in: head) else { return nil }
        let focused = number(after: "\"lastFocusedAt\":", in: head) ?? 0
        let text = String(decoding: head, as: UTF8.self)
        return Header(cli: cli, entry: Entry(url: url, localId: url.deletingPathExtension().lastPathComponent,
                                             title: title(in: text), focused: focused))
    }

    /// The digits right after `key`.
    private static func number(after key: String, in data: Data) -> Double? {
        guard let r = data.range(of: Data(key.utf8)) else { return nil }
        var v: Double = 0, any = false
        for b in data[r.upperBound...].prefix(20) {
            guard b >= 48 && b <= 57 else { break }
            v = v * 10 + Double(b - 48); any = true
        }
        return any ? v : nil
    }

    private static func string(after key: String, until count: Int, in data: Data) -> String? {
        guard let r = data.range(of: Data(key.utf8)), data.count >= r.upperBound + count else { return nil }
        return String(decoding: data[r.upperBound..<(r.upperBound + count)], as: UTF8.self)
    }

    private static let titleRE = try! NSRegularExpression(pattern: #""title":"((?:[^"\\]|\\.)*)""#)

    /// The session's title (it follows "isArchived" in the file).
    private static let titleSourceRE = try! NSRegularExpression(pattern: #""title":"((?:[^"\\]|\\.)*)","titleSource""#)

    private static func title(in text: String) -> String {
        // "title" is always followed by "titleSource"; match on that so a missing "isArchived" doesn't lose it.
        if let m = titleSourceRE.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)), m.numberOfRanges > 1,
           let data = "[\"\((text as NSString).substring(with: m.range(at: 1)))\"]".data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [String], let t = arr.first { return t }
        guard let after = text.range(of: "\"isArchived\":") else { return "" }
        let tail = String(text[after.upperBound...])
        guard let m = titleRE.firstMatch(in: tail, range: NSRange(location: 0, length: (tail as NSString).length)), m.numberOfRanges > 1,
              let data = "[\"\((tail as NSString).substring(with: m.range(at: 1)))\"]".data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String], let t = arr.first else { return "" }
        return t
    }
}
