import Foundation

/// Hermes telling a bot that work it left running in the background has moved on: a job
/// finished, matched what it was watching for, or is still running. Hermes puts it in the
/// chat as a message from the person (`agent/completion_notices/rendering.py`), on some
/// routes with nothing else to mark it, and its own app tells it apart by how it reads
/// (`PROCESS_NOTIFICATION_RE` in `apps/desktop/src/components/assistant-ui/thread/content.ts`)
/// or by the kind the gateway gave the row (`NOTICE_DISPLAY_KINDS` in `hydration.ts`): shown
/// as a quiet line, never as something the person said. Read the same way here.
public struct BackgroundNotice: Sendable, Equatable {
    /// What happened, in the app's words.
    public let summary: String
    /// The command the job ran, as Hermes gave it; none for several jobs at once.
    public let command: String?

    public init(summary: String, command: String?) {
        self.summary = summary
        self.command = command
    }

    /// The kind a gateway gives the row it writes when a background job finishes. Other
    /// kinds Hermes writes in the person's place (a routine's output, a delegation finished)
    /// mean something else and are left as they were.
    static let kind = "process_complete"

    /// The notice a user row holds, or nil for anything the person could have typed. Unmarked,
    /// it must open as one of Hermes's own and close with its bracket, as Hermes's app
    /// requires; a row the gateway marked as a finished job is one whatever it says, even cut
    /// short (Hermes keeps only the head of a long row, `session_stored_reads.py`).
    public static func read(_ text: String, kind: String? = nil) -> BackgroundNotice? {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let marked = kind == Self.kind
        guard let summary = summary(of: text), marked || text.hasSuffix("]") else {
            return marked ? title(text) : nil
        }
        guard summary != batch else { return BackgroundNotice(summary: summary, command: nil) }
        return BackgroundNotice(summary: summary, command: command(in: text))
    }

    /// The job's command: the `Command:` line straight above the heading of what it printed, as
    /// Hermes writes them (`format_process_notification`). The task above it, the command itself
    /// and its output may all run over several lines and hold lines like these, so where more
    /// than one line fits, or none, no command is shown rather than a wrong one.
    private static func command(in text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
        let headings: Set<Substring> = ["Output:", "Matched output:", "Output since last heartbeat:"]
        let found = zip(lines, lines.dropFirst())
            .filter { $0.hasPrefix("Command: ") && headings.contains($1) }
            .map { String($0.0.dropFirst("Command: ".count)).trimmingCharacters(in: .whitespaces) }
        guard found.count == 1, let command = found.first, !command.isEmpty else { return nil }
        return command
    }

    private static let batch = "Several background jobs finished"

    /// A marked row that does not open as a notice. Hermes stores the notice itself and keeps
    /// its short title (`process_completion_display_text`, "Background Process Failed (exit 1):
    /// make") in the row's metadata, but a gateway that hands the title back as the row's
    /// words is read for it; anything else marked so says only that a job finished.
    private static func title(_ text: String) -> BackgroundNotice {
        let line = text.prefix { $0 != "\n" }
        if line.hasSuffix(" Background Processes Finished") { return BackgroundNotice(summary: batch, command: nil) }
        guard line.hasPrefix("Background Process ") else { return BackgroundNotice(summary: "A background job finished", command: nil) }
        let rest = line.dropFirst("Background Process ".count)
        let head = rest.prefix { $0 != ":" }
        let command = rest.dropFirst(head.count).dropFirst().trimmingCharacters(in: .whitespaces)
        let summary = if head.hasPrefix("Terminated") {
            "A background job was stopped"
        } else if head.hasPrefix("Lost") {
            "A background job was lost"
        } else if head.hasPrefix("Failed"), let code = head.range(of: "(exit ").map({ head[$0.upperBound...].prefix { $0 != ")" } }), !code.isEmpty, code != "?" {
            "A background job ended (exit code \(code))"
        } else if head.hasPrefix("Failed") {
            "A background job ended"
        } else {
            "A background job finished"
        }
        return BackgroundNotice(summary: summary, command: command.isEmpty ? nil : command)
    }

    /// What a roster preview says in place of one of these notices, cut short as the gateway
    /// cuts previews (to 80 characters and "...", its closing bracket gone), or nil for anything
    /// else: a preview that was not cut and does not close as a notice is what was typed.
    public static func preview(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasSuffix("...") || text.hasSuffix("]") else { return nil }
        return summary(of: text)
    }

    /// The app's words for the notice's first line, or nil when it does not open as one.
    private static func summary(of text: String) -> String? {
        let headline = text.prefix { $0 != "\n" }
        if headline.hasPrefix("[IMPORTANT: Background process ") {
            if headline.contains(" completed normally") { return "A background job finished" }
            if headline.contains(" matched watch pattern") { return "A background job found what it was watching for" }
            if headline.contains(" terminated by ") { return "A background job was stopped" }
            if headline.contains(" marked lost ") { return "A background job was lost" }
            if let code = exitCode(in: headline), code != "0" { return "A background job ended (exit code \(code))" }
            return "A background job ended"
        }
        // Several finishing together, under one header (`ProcessNotificationBatch.render`), or
        // folded while the bot was busy (`session_automation.py`).
        if headline.hasPrefix("[IMPORTANT: "), headline.dropFirst("[IMPORTANT: ".count).prefix(while: \.isNumber).count > 0,
           headline.contains(" background processes completed") || headline.contains(" background process results arrived") {
            return batch
        }
        if headline.hasPrefix("[Background process "), headline.contains(" heartbeat #") {
            return "A background job is still running"
        }
        return nil
    }

    /// The code in "(exit code 1)" or "(exit code 143, SIGTERM)".
    private static func exitCode(in headline: Substring) -> String? {
        guard let start = headline.range(of: "(exit code ")?.upperBound else { return nil }
        let code = headline[start...].prefix { $0 != ")" && $0 != "," }
        return code.isEmpty || code == "?" ? nil : String(code)
    }
}
