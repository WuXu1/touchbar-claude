import Cocoa
import Darwin

enum ClaudeApp {
    static let desktopBundleId = "com.anthropic.claudefordesktop"
}

/// Is Claude running? The Claude desktop app, or Claude Code in a terminal (or an editor).
/// Touchbar Claude shows itself only while one is, and tucks itself away when they've all quit.
enum ClaudePresence {
    /// Hidden testing switch (`defaults write com.touchbarclaude.app ignoreDesktopApp -bool YES`):
    /// count only Claude Code in a terminal, as if the Claude app weren't open.
    static var ignoreDesktop: Bool { UserDefaults.standard.bool(forKey: "ignoreDesktopApp") }

    static func isRunning() -> Bool {
        if !ignoreDesktop,
           !NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.desktopBundleId).isEmpty { return true }
        return cliRunning()
    }

    /// A Claude Code process: the native install (~/.local/share/claude/versions/<version>), any
    /// executable named "claude" (Homebrew, the Claude app's own copy), or Node running the npm package.
    static func cliRunning() -> Bool {
        if let pid = lastFound, isClaudeProcess(pid) { return true }   // still the same one: no need to look again
        lastFound = nil
        // One call lists every process with its short name; only likely names get a closer look.
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return false }
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = procs.count * stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return false }
        let me = getpid()
        for p in procs.prefix(size / stride) {
            let pid = p.kp_proc.p_pid
            guard pid > 0, pid != me else { continue }
            let name = withUnsafeBytes(of: p.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            // "claude", "node", or a version number (the native install's binary is named after its version)
            guard name == "claude" || name == "node" || (name.first?.isNumber == true && name.allSatisfy { $0.isNumber || $0 == "." })
            else { continue }
            if isClaudeProcess(pid) { lastFound = pid; return true }
        }
        return false
    }

    private static var lastFound: pid_t?

    private static func isClaudeProcess(_ pid: pid_t) -> Bool {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))   // PROC_PIDPATHINFO_MAXSIZE
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
        let path = String(cString: buf)
        if ignoreDesktop, path.contains("/Claude.app/") || path.contains("/Application Support/Claude/") { return false }
        if isClaude(path) { return !isHeadlessOrOpenCode(pid) }
        return path.hasSuffix("/node") && arguments(pid).contains { $0.contains("claude-code") || $0.hasSuffix("/claude") }
    }

    /// `claude -p` (print / SDK mode), or anything running under opencode: not the Claude the bar is for.
    private static func isHeadlessOrOpenCode(_ pid: pid_t) -> Bool {
        let args = arguments(pid)
        if args.contains("-p") || args.contains("--print") { return true }
        var p = pid
        for _ in 0..<25 {
            p = parentPid(p)
            guard p > 1 else { break }
            var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            if proc_pidpath(p, &buf, UInt32(buf.count)) > 0, String(cString: buf).lowercased().contains("opencode") { return true }
        }
        return false
    }

    private static func parentPid(_ pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    static func isClaude(_ path: String) -> Bool {
        path.contains("/claude/versions/") || (path as NSString).lastPathComponent == "claude"
    }

    /// A process's command-line arguments (KERN_PROCARGS2: argc, exec path, padding, then argv).
    private static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }   // the executable path
        while i < size, buf[i] == 0 { i += 1 }   // padding
        var out: [String] = []
        while out.count < argc, i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            out.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return out
    }
}
