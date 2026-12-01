import Cocoa
import ApplicationServices

/// Listens to the Claude desktop app's own accessibility notifications, so the bar hears about a change the moment
/// the app makes it instead of finding out on its next look:
/// - the status row's button changes its title in place ("Thinking running" → "Running a command running");
/// - the window's page title changes to "<session> - Claude Code" when you switch session.
/// Polling (see ClaudeAppText, DesktopSessions) stays as a safety net for anything that doesn't announce itself.
final class ClaudeAppEvents {
    static let shared = ClaudeAppEvents()

    private let lock = NSLock()
    private var started = false

    /// Start listening (once). Needs the Accessibility permission; until it's granted this just keeps checking.
    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        let t = Thread { [weak self] in self?.run() }
        t.name = "touchbarclaude.appevents"
        t.qualityOfService = .userInitiated
        t.start()
    }

    // MARK: The listening thread

    private func run() {
        var observer: AXObserver?
        var observed: pid_t = 0
        while true {
            if AXIsProcessTrusted(),
               let app = NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.desktopBundleId).first {
                if observer == nil || observed != app.processIdentifier {
                    if let old = observer { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(old), .defaultMode) }
                    observer = Self.makeObserver(for: app.processIdentifier)
                    observed = app.processIdentifier
                }
            } else if let old = observer {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(old), .defaultMode)
                observer = nil
            }
            // Events are handled the instant they arrive; the slice only bounds how soon a restarted app is noticed.
            CFRunLoopRunInMode(.defaultMode, 1.0, false)
        }
    }

    private static func makeObserver(for pid: pid_t) -> AXObserver? {
        var obs: AXObserver?
        guard AXObserverCreate(pid, axCallback, &obs) == .success, let obs else { return nil }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)   // Electron builds its tree only when asked
        AXObserverAddNotification(obs, el, "AXTitleChanged" as CFString, nil)
        // A row appearing (a turn starting) isn't a title change: these are what the app announces around it.
        AXObserverAddNotification(obs, el, "AXLiveRegionChanged" as CFString, nil)
        AXObserverAddNotification(obs, el, "AXCreated" as CFString, nil)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
        return obs
    }

    // MARK: Handling

    fileprivate func handle(_ element: AXUIElement, _ notification: String) {
        if notification == "AXLiveRegionChanged" || notification == "AXCreated" {
            ClaudeAppText.shared.nudge()
            return
        }
        guard notification == "AXTitleChanged" else { return }
        func str(_ a: String) -> String { var v: CFTypeRef?; AXUIElementCopyAttributeValue(element, a as CFString, &v); return v as? String ?? "" }
        let role = str(kAXRoleAttribute)
        let title = str(kAXTitleAttribute)
        if role == "AXButton", title.hasSuffix(" running"), title.count > 8 {
            ClaudeAppText.shared.rowChanged(element, words: String(title.dropLast(8)))
        } else if role == "AXButton" {
            ClaudeAppText.shared.rowMayHaveEnded(element)
        } else if role == "AXWebArea", title.hasSuffix(" - Claude Code") {
            DesktopSessions.shared.viewedTitleChanged(String(title.dropLast(" - Claude Code".count)))
        }
    }
}

private let axCallback: AXObserverCallback = { _, element, notification, _ in
    ClaudeAppEvents.shared.handle(element, notification as String)
}
