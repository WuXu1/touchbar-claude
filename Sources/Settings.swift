import Foundation

/// Everything you can change from the menu bar icon. Plain UserDefaults, so it also works from Terminal:
/// `defaults write com.touchbarclaude.app <key> -bool NO`.
enum Settings {
    private static let d = UserDefaults.standard

    private static func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }

    // Claude page
    /// The shine sweeping over the status words, like the Claude app's.
    static var shine: Bool { bool("shine", true) }
    /// The Claude app's loading animation next to the status words.
    static var spinner: Bool { bool("spinner", true) }
    /// Tapping the Claude section opens the active session in the Claude app.
    static var tapOpens: Bool { bool("tapOpens", true) }
    /// Three quick taps hide the bar.
    static var tripleTapHides: Bool { bool("tripleTapHides", true) }

    // Usage page
    static var showTokens: Bool { bool("showTokens", true) }
    static var showSessions: Bool { bool("showSessions", true) }
    /// 0: work it out from the model, otherwise the window size in tokens.
    static var contextWindow: Int { d.integer(forKey: "contextWindow") }

    // Where it looks
    /// The main page follows the session you last viewed in the Claude app, switching as you do.
    static var followViewed: Bool { bool("followViewed", true) }
    /// The Claude desktop app wins when it and a terminal session are both active.
    static var desktopFirst: Bool { bool("desktopFirst", true) }
    /// 0: Claude, 1: usage, 2: whichever you were on.
    static var startPage: Int { d.integer(forKey: "startPage") }
    static var lastPage: Int {
        get { d.integer(forKey: "lastPage") }
        set { d.set(newValue, forKey: "lastPage") }
    }

    static func set(_ value: Any, for key: String) { d.set(value, forKey: key) }
    static func flip(_ key: String, default fallback: Bool) -> Bool {
        let v = !bool(key, fallback)
        d.set(v, forKey: key)
        return v
    }

    /// How many tokens fit in this model's context window, for the "/1M".
    static func contextWindow(model: String, tokens: Int) -> Int {
        if contextWindow > 0 { return contextWindow }
        if model.contains("[1m]") || tokens > 200_000 { return 1_000_000 }
        // The Claude 5 family has a 1M window; older models 200k.
        if model.range(of: #"claude-[a-z]+-5"#, options: .regularExpression) != nil { return 1_000_000 }
        return 200_000
    }
}
