import Foundation

/// The scheduler reports the outcome, but not the text delivered to a chat. Don't
/// surface raw cron errors, which can contain paths, addresses or credentials.
public struct Routine: Sendable, Equatable, Identifiable, Decodable {
    public enum Outcome: Sendable, Equatable {
        case completed, failed, cancelled, deliveryFailed, deliveryUnconfirmed, missed
    }

    public let id: String
    public let name: String
    public let taggedBot: String?
    public let schedule: String
    public let timeZone: String?
    public let isEnabled: Bool
    public let state: String?
    public let nextRun: Date?
    public let lastRun: Date?
    public let outcome: Outcome?
    public let skills: [String]

    /// Set only by a list that named the profile it actually read. An old gateway's
    /// tag or boolean flag suffices for display, never for addressing a job.
    public fileprivate(set) var profile: String?
    fileprivate let hasEnabled: Bool
    public var canChange: Bool {
        profile != nil && hasEnabled && (state == nil || state == (isEnabled ? "scheduled" : "paused"))
    }

    public init(from decoder: Decoder) throws {
        let job = try JSONValue(from: decoder)
        func field(_ key: String) -> String? {
            guard let value = job[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
        func date(_ key: String) -> Date? {
            guard let value = field(key) else { return nil }
            return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                ?? (try? Date.ISO8601FormatStyle().parse(value))
        }
        guard let key = field("job_id"), key == job["job_id"]?.stringValue else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Missing job ID"))
        }
        id = key
        var given = field("name") ?? ""
        if given.hasPrefix("[bot:"), let end = given.firstIndex(of: "]") {
            taggedBot = String(given[given.index(given.startIndex, offsetBy: 5)..<end])
            given = String(given[given.index(after: end)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            taggedBot = nil
        }
        name = given.isEmpty ? "Routine" : given
        schedule = field("schedule") ?? ""
        timeZone = field("timezone")
        state = field("state")
        if case .bool(let enabled) = job["enabled"] {
            hasEnabled = true
            isEnabled = enabled
        } else {
            hasEnabled = false
            isEnabled = state != "paused"
        }
        nextRun = isEnabled && state != "completed" && state != "error" ? date("next_run_at") : nil
        lastRun = date("last_run_at")
        if case .array(let values) = job["skills"], !values.isEmpty {
            skills = values.compactMap(\.stringValue).filter { !$0.isEmpty }
        } else {
            skills = field("skill").map { [$0] } ?? []
        }

        let status = field("last_status")
        if field("last_fire_error") != nil || job["last_fire_error"]?["at"]?.stringValue != nil {
            outcome = .missed
        } else if status == "cancelled" {
            outcome = .cancelled
        } else if status == "error" || field("last_error") != nil {
            outcome = .failed
        } else if status == "delivery_failed" || field("last_delivery_error") != nil {
            outcome = .deliveryFailed
        } else if case .array(let recipients) = job["last_delivery_unverified"], !recipients.isEmpty {
            outcome = .deliveryUnconfirmed
        } else {
            outcome = status == "ok" ? .completed : nil
        }
    }
}

extension GatewayClient {
    public func routines(of profile: String, isMain: Bool = false, requireComplete: Bool = false) async throws -> [Routine] {
        let result = try await request("cron.manage", .object([
            "action": .string("list"),
            "profile": .string(profile),
            "include_disabled": .bool(true),
        ]))
        if result["success"] == .bool(false) || result["error"]?.stringValue != nil {
            throw GatewayError.rejected(code: 0, message: result["error"]?.stringValue ?? "")
        }
        guard case .array(let jobs)? = result["jobs"] else { throw GatewayError.unexpectedReply(method: "cron.manage") }
        let scoped = result["scoped"]
        if let owner = scoped?.stringValue, owner != profile { throw GatewayError.unexpectedReply(method: "cron.manage") }
        let all = jobs.compactMap { try? $0.decode(Routine.self) }
        let byID = Dictionary(grouping: all, by: \.id)
        let rows: [Routine] = all.compactMap { routine in
            // Ambiguous IDs cannot address a single job or identify a single row.
            guard byID[routine.id]?.count == 1 else { return nil }
            if let tag = routine.taggedBot {
                guard tag.lowercased() == profile.lowercased() else { return nil }
            } else if scoped != .string(profile), scoped != .bool(true), !isMain {
                return nil
            }
            var row = routine
            if scoped == .string(profile), result["success"] == .bool(true), Self.isBotID(profile),
               row.id != "unknown", row.id.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}/) != nil {
                row.profile = profile
            }
            return row
        }
        // A partial read can still show useful rows. It cannot prove a job
        // disappeared or provide a safe baseline for changes in chat.
        if requireComplete {
            guard scoped == .string(profile), result["success"] == .bool(true),
                  rows.count == jobs.count, rows.allSatisfy({ $0.profile == profile && $0.hasEnabled }),
                  result["count"] == nil || result["count"] == .number(Double(rows.count)) else {
                throw GatewayError.unexpectedReply(method: "cron.manage")
            }
        }
        return rows
    }

    /// cron.manage takes the ID in "name". Check the current socket's scope and
    /// the intended job again before writing. Never retry an uncertain write.
    public func setRoutine(_ routine: Routine, enabled: Bool, of profile: String) async throws {
        let socket = sockets
        guard routine.profile == profile, routine.canChange, routine.isEnabled != enabled,
              let current = try await routines(of: profile).first(where: { $0.id == routine.id }),
              sockets == socket, current.profile == profile, current.canChange, current.isEnabled != enabled,
              current.name == routine.name, current.schedule == routine.schedule, current.timeZone == routine.timeZone else {
            throw GatewayError.unexpectedReply(method: "cron.manage")
        }
        try Task.checkCancellation()
        let result = try await request("cron.manage", .object([
            "action": .string(enabled ? "resume" : "pause"),
            "name": .string(routine.id),
            "profile": .string(profile),
        ]))
        guard result["success"] == .bool(true), result["error"]?.stringValue == nil,
              result["job"]?["job_id"] == .string(routine.id),
              result["job"]?["enabled"] == .bool(enabled) else {
            throw GatewayError.unexpectedReply(method: "cron.manage")
        }
    }

    /// Whether a name is one a gateway could have given a bot. Anything else is never put
    /// on the gateway's command line.
    static func isBotID(_ id: String) -> Bool {
        id.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) != nil
    }

    /// Deletes a bot from the gateway, with its chat, memory and routines. It cannot be
    /// undone. The main bot is never deleted. The gateway has no method of its own for
    /// this; Hermes's own app does it the same way, through the gateway's command line.
    public func deleteBot(id: String) async throws {
        guard id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "default" else {
            throw GatewayError.rejected(code: 0, message: "The main bot can't be deleted.")
        }
        guard Self.isBotID(id) else {
            throw GatewayError.rejected(code: 0, message: "“\(id)” is not a bot's name on a gateway.")
        }
        // The gateway gives up after a minute; this side waits a little longer to hear so.
        let result = try await request("cli.exec", .object([
            "argv": .array([.string("profile"), .string("delete"), .string(id), .string("--yes")]),
            "timeout": .number(60),
        ]), timeout: .seconds(75))
        let code = result["code"]?.numberValue.flatMap { Int(exactly: $0) }
        if result["blocked"] == .bool(true) || code != 0 {
            let said = [result["hint"]?.stringValue, result["output"]?.stringValue]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && $0 != "(no output)" } ?? ""
            throw GatewayError.rejected(code: code ?? 0, message: said)
        }
    }
}

/// Who a bot is, beyond its name and face: the line saying what it is for, and its soul,
/// the few paragraphs that shape how it talks. Both belong to Hermes, not to this app.
public struct BotPersonality: Sendable, Equatable {
    public let description: String
    public let soul: String

    public init(description: String, soul: String) {
        self.description = description
        self.soul = soul
    }
}

/// How much of a bot's chat the gateway is holding in mind, and how much it has used, as
/// the bot's agent counts them while the chat is open on the gateway.
public struct ChatUsage: Sendable, Equatable {
    /// Tokens the chat now fills of the model's context window, and the window's size.
    /// Nil when the gateway can't tell, as before the bot has answered since it started.
    public let contextUsed: Int?
    public let contextMax: Int?
    /// Tokens sent and received since the bot's agent last started on the gateway. Nil
    /// before it has called the model.
    public let tokens: Int?

    public init(contextUsed: Int?, contextMax: Int?, tokens: Int?) {
        self.contextUsed = contextUsed
        self.contextMax = contextMax
        self.tokens = tokens
    }

    /// How full the context window is, from 0 to 1.
    public var contextFraction: Double? {
        guard let contextUsed, let contextMax, contextMax > 0 else { return nil }
        return min(1, max(0, Double(contextUsed) / Double(contextMax)))
    }
}

extension GatewayClient {
    /// A bot's description and soul as the gateway holds them now.
    public func personality(of id: String) async throws -> BotPersonality {
        let result = try await request("profiles.describe", .object(["name": .string(id)]))
        guard case .object = result else { throw GatewayError.unexpectedReply(method: "profiles.describe") }
        return BotPersonality(
            description: result["description"]?.stringValue ?? "",
            soul: result["soul"]?.stringValue ?? "")
    }

    /// Saves a bot's description, its soul, or both; nil leaves one as it is. The gateway
    /// answers each part apart, and can answer with success having saved nothing, so each
    /// part sent must say it was saved.
    public func savePersonality(description: String? = nil, soul: String? = nil, forBot id: String) async throws {
        var params: [String: JSONValue] = ["name": .string(id)]
        if let description { params["description"] = .string(description) }
        if let soul { params["soul"] = .string(soul) }
        guard params.count > 1 else { return }
        let result = try await request("profiles.configure", .object(params))
        let saved = (description == nil || result["applied"]?["description"] == .bool(true))
            && (soul == nil || result["applied"]?["soul"] == .bool(true))
        if result["ok"] == .bool(false) || !saved {
            throw GatewayError.rejected(code: 0, message: "")
        }
    }

    /// Asks the gateway to build a chat's instructions afresh on its next turn, so a new
    /// soul is taken up then. Without this a chat carries on with the soul it started with,
    /// to keep the model's cache warm, until its agent next starts. The gateway has no
    /// method for it; Hermes's own command line does it.
    public func renewInstructions(ofChat chatID: String, forBot id: String) async throws {
        guard Self.isBotID(id) else {
            throw GatewayError.rejected(code: 0, message: "“\(id)” is not a bot's name on a gateway.")
        }
        // Nothing that could be read as an option or more than one word goes on the command line.
        guard chatID.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}/) != nil else {
            throw GatewayError.rejected(code: 0, message: "Not a chat's id.")
        }
        let result = try await request("cli.exec", .object([
            "argv": .array(["--profile", id, "sessions", "refresh-prompts", "--session", chatID, "--json"].map { .string($0) }),
            "timeout": .number(30),
        ]), timeout: .seconds(45))
        let code = result["code"]?.numberValue.flatMap { Int(exactly: $0) }
        if result["blocked"] == .bool(true) || code != 0 {
            throw GatewayError.rejected(code: code ?? 0, message: result["output"]?.stringValue ?? "")
        }
    }

    /// How full a bot's open chat is, and what it has used. Only an open chat can say.
    /// Where the session authority handles chats it answers `session.stats` and not the
    /// older route's `session.usage`, with the same counts under other names.
    public func usage(of chat: LiveChat, profile: String) async throws -> ChatUsage {
        let authority = usesSessionAuthority
        let method = authority ? "session.stats" : "session.usage"
        let result = try await request(method, .object([
            "session_id": .string(chat.sessionID),
            "profile": .string(profile),
        ]))
        guard case .object = result else { throw GatewayError.unexpectedReply(method: method) }
        func count(_ key: String) -> Int? {
            guard let value = result[key]?.numberValue, value.isFinite, value >= 0, value < 1e15 else { return nil }
            return Int(value)
        }
        let calls = count(authority ? "api_calls" : "calls") ?? 0
        let max = count(authority ? "context_length" : "context_max").flatMap { $0 > 0 ? $0 : nil }
        // Before the model has been called since the agent started, the gateway says none
        // of the window is used; that is not known, not empty.
        let used = calls > 0 ? count(authority ? "context_tokens" : "context_used") : nil
        let tokens = calls > 0 ? count(authority ? "total_tokens" : "total") : nil
        return ChatUsage(contextUsed: max == nil ? nil : used, contextMax: used == nil ? nil : max, tokens: tokens)
    }
}
