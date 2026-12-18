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

    /// The job was a message to another bot being delivered, and this is how it ended. Hermes
    /// carries one bot's message to another with a background job of the sender's
    /// (`bots/dm_delivery.py`), so the other bot's answer comes back as that job finishing.
    public let delivery: Delivery?

    public struct Delivery: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable {
            /// The other bot answered.
            case answered
            /// It took the message and said nothing back, as for one that wanted no answer.
            case delivered
            /// It did not answer: not reached, still at work, stopped.
            case unanswered
            /// The job ended and what Hermes kept of it does not say how.
            case unknown
        }

        /// The bot the message went to, by its id on the gateway, where that can be told.
        public let profile: String?
        /// The handle Hermes named it by in what the job printed, where it did.
        public let handle: String?
        public let outcome: Outcome
        /// It went to several bots at once, and the outcome is all of theirs together.
        public let isSeveral: Bool
        /// It went to a bot on another machine, named as Hermes names it ("@garden on mini").
        public let elsewhere: String?

        public init(profile: String?, handle: String? = nil, outcome: Outcome, isSeveral: Bool = false, elsewhere: String? = nil) {
            self.profile = profile
            self.handle = handle
            self.outcome = outcome
            self.isSeveral = isSeveral
            self.elsewhere = elsewhere
        }
    }

    public init(summary: String, command: String?, delivery: Delivery? = nil) {
        self.summary = summary
        self.command = command
        self.delivery = delivery
    }

    /// What a job that carried a message to another bot says of itself, read from the job's
    /// own command, the one line of the notice Hermes writes it on. Hermes carries messages
    /// by three runners (`bots/dm_delivery.py`, `bots/dm_coordination.py`, `bots/relay.py`):
    ///  - `--run-delivery … <hermes> -p <bot>`, to one bot on this gateway, named last on the
    ///    line; what it prints leads with one sentence on how it ended (`outcome_line`);
    ///  - `--fan-out <file>`, to several at once, whose sentence is every bot's joined;
    ///  - `--wait-reply <file> <who> <seconds>`, to a bot on another machine, which prints
    ///    "Reply from <who>:" and the answer.
    /// A delivery by a peer gateway (`… -p <the sender> peer dm <target>`) prints the answer
    /// alone and names only the sender, so it is left as any other job: said wrong, it would
    /// put the sender's own name and face to it.
    static func delivery(command: String?, in text: String) -> Delivery? {
        guard let command else { return nil }
        let said = text.firstMatch(of: /"outcome":\s*"((?:[^"\\]|\\.)*)"/).map { String($0.1) }
        func outcome(_ sentence: String?) -> Delivery.Outcome {
            guard let sentence else { return .unknown }
            if sentence.contains(" never answered") { return .unanswered }
            if sentence.contains(" answered.") { return .answered }
            if sentence.contains(" without replying") { return .delivered }
            return .unknown
        }
        if command.contains(" --fan-out ") {
            // Every bot's sentence in one: answered only if none of them did not.
            return Delivery(profile: nil, handle: nil, outcome: outcome(said), isSeveral: true)
        }
        if command.contains(" --wait-reply ") {
            let who = text.firstMatch(of: /(?m)^Reply\ from\ (.+):$/).map { String($0.1) }
            return Delivery(profile: nil, handle: nil, outcome: who == nil ? .unknown : .answered, elsewhere: who ?? "a bot on another machine")
        }
        guard command.contains(" --run-delivery "), !command.contains(" peer dm "),
              let bot = command.firstMatch(of: /hermes(?:\.exe)?['"]?\ -p\ ['"]?([a-z0-9][a-z0-9_-]{0,63})['"]?\s*$/) else { return nil }
        // The sentence names a bot other than the main one by its handle ("@garden answered.").
        let handle = said?.firstMatch(of: /^@([a-z0-9][a-z0-9_-]{0,63})\ /).map { String($0.1) }
        return Delivery(profile: String(bot.1), handle: handle, outcome: outcome(said))
    }

    /// The app's words for a delivery where it has no bot of its own to name.
    static func words(for delivery: Delivery) -> String {
        if let who = delivery.elsewhere {
            return delivery.outcome == .answered ? "\(who) answered" : "A message to \(who) ended"
        }
        if delivery.isSeveral {
            return switch delivery.outcome {
            case .answered: "The other bots answered"
            case .delivered: "Delivered to the other bots"
            case .unanswered: "Not every bot answered"
            case .unknown: "A message to other bots ended"
            }
        }
        return switch delivery.outcome {
        case .answered: "Another bot answered"
        case .delivered: "Delivered to another bot"
        case .unanswered: "Another bot didn't answer"
        case .unknown: "A message to another bot ended"
        }
    }

    /// The kind a gateway gives the row it writes when a background job finishes. Other
    /// kinds Hermes writes in the person's place (a routine's output, a delegation finished)
    /// mean something else and are left as they were.
    static let kind = "process_complete"

    static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The notice a user row holds, or nil for anything the person could have typed. Unmarked,
    /// it must open as one of Hermes's own and close with its bracket, as Hermes's app
    /// requires; a row the gateway marked as a finished job is one whatever it says, even cut
    /// short (Hermes keeps only the head of a long row, `session_stored_reads.py`).
    public static func read(_ text: String, kind: String? = nil) -> BackgroundNotice? {
        let text = normalized(text)
        let marked = kind == Self.kind
        guard let summary = summary(of: text), marked || text.hasSuffix("]") else {
            return marked ? title(text) : nil
        }
        guard summary != batch else { return BackgroundNotice(summary: summary, command: nil) }
        // Only a job that has ended: one still running, or that matched what it watches for,
        // says so as any other job does.
        let ended = !text.hasPrefix("[Background process ") && !text.prefix { $0 != "\n" }.contains(" matched watch pattern")
        // The command is the one line above what the job printed: a job that only printed
        // another's command is not that job.
        let command = command(in: text)
        if ended, let delivery = delivery(command: command, in: text) {
            // Said without a bot's name here; the app puts its name and face to it where it can.
            return BackgroundNotice(summary: words(for: delivery), command: nil, delivery: delivery)
        }
        return BackgroundNotice(summary: summary, command: command)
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
        // A message to another bot, of which only the title came: how it ended is not known.
        if let delivery = delivery(command: command, in: "") {
            return BackgroundNotice(summary: words(for: delivery), command: nil, delivery: delivery)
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
