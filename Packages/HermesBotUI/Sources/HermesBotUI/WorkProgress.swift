import Foundation

/// A name for an observed action, without arguments or guesses about its outcome.
/// Tool starts are reported more widely than completions, so use nouns here.
public struct WorkStep: Equatable, Sendable {
    public let title: String
    let emoji: String?

    let member: String?
    let queued: Bool

    public init(member: String, title: String, queued: Bool = false) {
        self.member = member
        self.queued = queued
        self.title = title
        emoji = nil
    }

    public init(tool: String) {
        member = nil
        queued = false
        (title, emoji) = switch tool {
        case "weather", "get_weather": ("Weather", "🌤️")
        case "web_search": ("Web search", "🔎")
        case "browser", "browser_exec", "browser_navigate", "browser_click", "browser_type",
             "browser_snapshot", "browser_scroll", "browser_screenshot", "web_extract": ("Web page", nil)
        case "calendar", "google_calendar": ("Calendar", "📅")
        case "email", "gmail": ("Mail", "✉️")
        case "notes": ("Notes", "📝")
        case "message_agent": ("Another bot", nil)
        case "read_file": ("File read", nil)
        case "write_file": ("File edit", nil)
        case "terminal": ("Terminal", nil)
        default: (tool.replacingOccurrences(of: "_", with: " "), nil)
        }
    }
}

public struct WorkProgress: Equatable, Sendable {
    public let began: Date
    let stopping: Bool
    let queued: Bool
    let team: String?

    static func elapsed(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \(seconds / 60 % 60)m"
    }
    public let steps: [WorkStep]

    public init(began: Date, stopping: Bool = false, team: String? = nil, queued: Bool = false, steps: [WorkStep] = []) {
        self.began = began
        self.stopping = stopping
        self.team = team
        self.queued = queued
        self.steps = steps
    }
}
