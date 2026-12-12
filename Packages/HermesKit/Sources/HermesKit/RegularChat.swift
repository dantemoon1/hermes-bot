import Foundation

/// A regular interactive chat session on a Hermes profile (outside canonical `"Bot Chat"` sessions).
public struct RegularChat: Sendable, Identifiable, Equatable, Decodable {
    public let id: String
    public let profile: String
    public private(set) var title: String
    public private(set) var preview: String
    public let startedAt: Date?
    public private(set) var lastActive: Date?
    public private(set) var messageCount: Int
    public private(set) var model: String?
    /// The provider serving `model`, as the gateway stored it (`billing_provider`); nil where
    /// it does not say.
    public private(set) var provider: String?
    public let source: String
    public private(set) var isPinned: Bool
    public private(set) var isArchived: Bool
    public private(set) var isUnread: Bool
    public let isHidden: Bool
    public let lineageRootID: String?

    /// Interactive chat listing exclusions: internal/automated sources and external messaging platforms.
    public static let excludedRegularSources: [String] = [
        "acp", "cron", "kanban", "oneshot", "subagent", "tool",
        "telegram", "discord", "slack", "mattermost", "matrix", "signal",
        "whatsapp", "bluebubbles", "photon", "homeassistant", "email", "sms",
        "webhook", "api_server", "weixin", "wecom", "qqbot", "yuanbao",
        "dingtalk", "feishu",
        // Platforms Hermes ships adapters for that its own app's list does not name yet.
        "irc", "google_chat", "teams", "line", "ntfy", "raft", "simplex", "whatsapp_cloud", "a2a", "buzz",
    ]

    public init(
        id: String,
        profile: String = "default",
        title: String = "",
        preview: String = "",
        startedAt: Date? = nil,
        lastActive: Date? = nil,
        messageCount: Int = 0,
        model: String? = nil,
        provider: String? = nil,
        source: String = "gui",
        isPinned: Bool = false,
        isArchived: Bool = false,
        isUnread: Bool = false,
        isHidden: Bool = false,
        lineageRootID: String? = nil
    ) {
        self.id = id
        self.profile = profile
        self.title = title
        self.preview = preview
        self.startedAt = startedAt
        self.lastActive = lastActive
        self.messageCount = messageCount
        self.model = model
        self.provider = provider
        self.source = source
        self.isPinned = isPinned
        self.isArchived = isArchived
        self.isUnread = isUnread
        self.isHidden = isHidden
        self.lineageRootID = lineageRootID
    }

    /// Title shown in the sidebar, header pill, and search: the explicit title if present,
    /// otherwise the first non-empty line of `preview`, or `"New Chat"`.
    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let firstLine = preview
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty })
        {
            if firstLine.count > 60 {
                return String(firstLine.prefix(59)).trimmingCharacters(in: .whitespaces) + "…"
            }
            return firstLine
        }
        return "New Chat"
    }

    /// View onto this session matching the shape used by `openChat`.
    public var chatRef: BotChat {
        BotChat(id: id, preview: preview, lastActive: lastActive, messageCount: messageCount, resolvedID: nil)
    }

    public func renamed(to newTitle: String) -> RegularChat {
        var copy = self
        copy.title = newTitle
        return copy
    }

    public func pinned(_ value: Bool) -> RegularChat {
        var copy = self
        copy.isPinned = value
        return copy
    }

    public func markedUnread(_ value: Bool) -> RegularChat {
        var copy = self
        copy.isUnread = value
        return copy
    }

    public func running(_ modelName: String, on provider: String? = nil) -> RegularChat {
        var copy = self
        copy.model = modelName
        copy.provider = provider
        return copy
    }

    enum CodingKeys: String, CodingKey {
        case id, profile, title, preview, model, source
        case provider = "billing_provider"
        case startedAt = "started_at"
        case lastActive = "last_active"
        case messageCount = "message_count"
        case isPinned = "pinned"
        case isArchived = "archived"
        case isUnread = "unread"
        case isHidden = "hidden"
        case lineageRootID = "_lineage_root_id"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        let decodedProfile = ((try? container.decodeIfPresent(String.self, forKey: .profile)) ?? nil) ?? ""
        profile = decodedProfile.isEmpty ? "default" : decodedProfile
        title = ((try? container.decodeIfPresent(String.self, forKey: .title)) ?? nil) ?? ""
        preview = ((try? container.decodeIfPresent(String.self, forKey: .preview)) ?? nil) ?? ""
        startedAt = Self.decodeDate(container, forKey: .startedAt)
        lastActive = Self.decodeDate(container, forKey: .lastActive)
        messageCount = (try? container.decodeIfPresent(Int.self, forKey: .messageCount)) ?? 0
        let decodedModel = ((try? container.decodeIfPresent(String.self, forKey: .model)) ?? nil) ?? ""
        model = decodedModel.isEmpty ? nil : decodedModel
        let decodedProvider = ((try? container.decodeIfPresent(String.self, forKey: .provider)) ?? nil) ?? ""
        provider = decodedProvider.isEmpty ? nil : decodedProvider
        source = ((try? container.decodeIfPresent(String.self, forKey: .source)) ?? nil) ?? ""
        isPinned = Self.decodeFlag(container, forKey: .isPinned)
        isArchived = Self.decodeFlag(container, forKey: .isArchived)
        isUnread = Self.decodeFlag(container, forKey: .isUnread)
        isHidden = Self.decodeFlag(container, forKey: .isHidden)
        let root = ((try? container.decodeIfPresent(String.self, forKey: .lineageRootID)) ?? nil) ?? ""
        lineageRootID = root.isEmpty ? nil : root
    }

    private static func decodeDate(_ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Date? {
        guard let seconds = (try? container.decodeIfPresent(Double.self, forKey: key)) ?? nil,
              seconds.isFinite, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func decodeFlag(_ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Bool {
        if let flag = try? container.decodeIfPresent(Bool.self, forKey: key) { return flag }
        if let number = try? container.decodeIfPresent(Int.self, forKey: key) { return number != 0 }
        return false
    }
}

/// A search match returned by `GET /api/sessions/search`.
public struct ChatSearchResult: Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let snippet: String
    public let lastActive: Date?
    public let source: String
    public let model: String?

    public init(id: String, title: String, snippet: String, lastActive: Date?, source: String, model: String?) {
        self.id = id
        self.title = title
        self.snippet = snippet
        self.lastActive = lastActive
        self.source = source
        self.model = model
    }

    /// Removes Hermes's search highlight marks (`>>>found<<<`, the only ones it sends) and
    /// escapes written out in the text (tool output is stored with its `\n` spelled), and
    /// makes each run of whitespace one space. A snippet is one grey line, so text that only
    /// looks like either (a Windows path, a conflict marker) loses those characters too.
    public static func stripTags(_ text: String) -> String {
        text
            .replacingOccurrences(of: ">>>", with: "")
            .replacingOccurrences(of: "<<<", with: "")
            .replacingOccurrences(of: "\\r\\n", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .replacingOccurrences(of: "\\r", with: " ")
            .replacingOccurrences(of: "\\t", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

/// Outcome of asking to switch the model of an individual regular chat session.
public enum SessionModelChange: Sendable, Equatable {
    case saved
    case needsConfirming(message: String, token: String?)
}

extension GatewayClient {
    private static func escapedSessionID(_ id: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_~"))
        return id.addingPercentEncoding(withAllowedCharacters: safe) ?? id
    }

    /// Lists regular interactive conversations on `profile`, pinned first then by recency,
    /// excluding internal/messaging sources and canonical `"Bot Chat"` rows.
    public func listRegularChats(profile: String = "default", limit: Int = 80, offset: Int = 0) async throws -> [RegularChat] {
        let result = try await sendHTTP("GET", "/api/sessions", query: [
            "profile": profile,
            "limit": String(limit),
            "offset": String(max(0, offset)),
            "min_messages": "1",
            "archived": "exclude",
            "order": "recent",
            "exclude_sources": RegularChat.excludedRegularSources.joined(separator: ","),
        ], profile: profile, as: "sessions.list")
        guard let result else { throw GatewayError.unsupported(method: "sessions.list") }
        guard case .array(let rows)? = result["sessions"] else {
            throw GatewayError.unexpectedReply(method: "sessions.list")
        }
        let chats = rows.compactMap { try? $0.decode(RegularChat.self) }
        guard rows.isEmpty || !chats.isEmpty else {
            throw GatewayError.unexpectedReply(method: "sessions.list")
        }
        let visible = chats.filter(Self.isShown)
        return visible.filter(\.isPinned) + visible.filter { !$0.isPinned }
    }

    private static func isShown(_ chat: RegularChat) -> Bool {
        !chat.isHidden && !chat.isArchived && chat.title.trimmingCharacters(in: .whitespacesAndNewlines) != botChatTitle
    }

    /// One regular chat by its session, as it has since gone on (a chat that was compressed
    /// goes on in another session). Nil where the gateway has none, or it is not one listed.
    public func regularChat(_ sessionID: String, profile: String = "default") async throws -> RegularChat? {
        let newest = try await sendHTTP(
            "GET", "/api/sessions/\(Self.escapedSessionID(sessionID))/latest-descendant", query: ["profile": profile],
            profile: profile, as: "sessions.latest_descendant")?["session_id"]?.stringValue ?? sessionID
        guard let row = try await sendHTTP(
            "GET", "/api/sessions/\(Self.escapedSessionID(newest))", query: ["profile": profile],
            profile: profile, as: "sessions.get")
        else { return nil }
        guard let chat = try? row.decode(RegularChat.self) else { throw GatewayError.unexpectedReply(method: "sessions.get") }
        return Self.isShown(chat) && !RegularChat.excludedRegularSources.contains(chat.source) ? chat : nil
    }

    /// Searches regular conversations on `profile` via SQLite FTS5 + title/ID matching.
    public func searchRegularChats(query: String, profile: String = "default", limit: Int = 20) async throws -> [ChatSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let result = try await sendHTTP("GET", "/api/sessions/search", query: [
            "q": trimmed,
            "limit": String(limit),
            "profile": profile,
            "exclude_sources": RegularChat.excludedRegularSources.joined(separator: ","),
        ], profile: profile, as: "sessions.search")
        guard let result else { throw GatewayError.unsupported(method: "sessions.search") }
        guard case .array(let rows)? = result["results"] else {
            throw GatewayError.unexpectedReply(method: "sessions.search")
        }
        return rows.compactMap { row -> ChatSearchResult? in
            let id = row["session_id"]?.stringValue ?? row["id"]?.stringValue ?? ""
            guard !id.isEmpty else { return nil }
            // Search looks through archived chats too; the list here does not show them.
            if row["archived"] == .bool(true) || row["archived"]?.numberValue.map({ $0 != 0 }) == true { return nil }
            let rawTitle = (row["title"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if rawTitle == botChatTitle { return nil }
            let rawPreview = ChatSearchResult.stripTags(row["preview"]?.stringValue ?? "")
            let rawSnippet = row["snippet"]?.stringValue ?? row["preview"]?.stringValue ?? ""
            let snippet = ChatSearchResult.stripTags(rawSnippet)
            let timestamp = row["last_active"]?.numberValue ?? row["session_started"]?.numberValue ?? row["started_at"]?.numberValue
            let lastActive = timestamp.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            let fallbackTitle: String
            if !rawPreview.isEmpty {
                fallbackTitle = rawPreview.count > 60
                    ? String(rawPreview.prefix(59)).trimmingCharacters(in: .whitespaces) + "…"
                    : rawPreview
            } else {
                fallbackTitle = "Untitled Chat"
            }
            return ChatSearchResult(
                id: id,
                title: rawTitle.isEmpty ? fallbackTitle : rawTitle,
                snippet: snippet,
                lastActive: lastActive,
                source: row["source"]?.stringValue ?? "",
                model: row["model"]?.stringValue
            )
        }
    }

    /// Creates and opens a brand-new regular chat on `profile`, optionally pinning model & reasoning.
    public func startRegularChat(
        profile: String = "default",
        model: ModelChoice? = nil,
        reasoning: ReasoningLevel? = nil,
        creationKey: String? = nil
    ) async throws -> LiveChat {
        let kind = await interfaceKindOnceGreeted()
        await questionsAdvertised()
        var params: [String: JSONValue] = [
            "profile": .string(profile),
            "source": .string(kind),
            "hidden": .bool(false),
            "follow_profile_config": .bool(false),
        ]
        if let model {
            params["model"] = .string(model.model)
            params["provider"] = .string(model.provider)
        }
        if let reasoning {
            let key = usesSessionAuthority ? "reasoning" : "reasoning_effort"
            params[key] = .string(reasoning.rawValue)
        }
        // The same key again makes no second chat. On the older route a gateway from before
        // the field refuses it as an unknown one (4000), and is then asked without; the
        // session authority has always known `request_id`.
        let result: JSONValue
        if let creationKey {
            var keyed = params
            keyed[usesSessionAuthority ? "request_id" : "idempotency_key"] = .string(creationKey)
            do {
                result = try await outOfSync("session.create") {
                    try await request("session.create", .object(keyed), timeout: .seconds(90))
                }
            } catch GatewayError.unsupported {
                result = try await request("session.create", .object(params), timeout: .seconds(90))
            }
        } else {
            result = try await request("session.create", .object(params), timeout: .seconds(90))
        }
        guard let sessionID = result["session_id"]?.stringValue, !sessionID.isEmpty else {
            throw GatewayError.unexpectedReply(method: "session.create")
        }
        let stored = result["stored_session_id"]?.stringValue
        return LiveChat(sessionID: sessionID, storedID: stored?.isEmpty == false ? stored : nil)
    }

    private func mutationFence(for sessionID: String, profile: String) async throws -> (requestID: String, revision: Int, generation: Int?)? {
        let id = Self.escapedSessionID(sessionID)
        guard let snapshot = try await sendHTTP(
            "GET",
            "/api/sessions/\(id)/mutation-snapshot",
            query: ["profile": profile],
            profile: profile,
            as: "sessions.mutation_snapshot"
        ) else {
            return nil
        }
        guard snapshot["exists"] != .bool(false),
              let revNum = snapshot["runtime_revision"]?.numberValue,
              revNum.isFinite, revNum >= 0
        else {
            throw GatewayError.rejected(code: 404, message: "This chat is no longer on the gateway.")
        }
        let generation = snapshot["runtime_generation"]?.numberValue.flatMap { Int(exactly: $0) }
        return (UUID().uuidString, Int(revNum), generation)
    }

    /// Whether a stored chat is still on the gateway. Nil where the gateway cannot say.
    public func regularChatExists(_ sessionID: String, profile: String = "default") async throws -> Bool? {
        let id = Self.escapedSessionID(sessionID)
        guard let snapshot = try await sendHTTP(
            "GET", "/api/sessions/\(id)/mutation-snapshot", query: ["profile": profile],
            profile: profile, as: "sessions.mutation_snapshot"
        ) else { return nil }
        return snapshot["exists"] != .bool(false)
    }

    /// Updates regular chat metadata (`title`, `pinned`, `archived`, `unread`) via fenced HTTP PATCH,
    /// falling back to unfenced PATCH on older gateways without `/mutation-snapshot`. The chat
    /// moving on between the fence and the change (a turn ending, another change of ours) is
    /// answered with a conflict: the fence is taken afresh and the change asked once more.
    public func updateRegularChat(
        _ sessionID: String,
        profile: String = "default",
        title: String? = nil,
        pinned: Bool? = nil,
        archived: Bool? = nil,
        unread: Bool? = nil
    ) async throws {
        do {
            try await updateRegularChatOnce(sessionID, profile: profile, title: title, pinned: pinned, archived: archived, unread: unread)
        } catch GatewayError.rejected(code: 409, _) {
            do {
                try await updateRegularChatOnce(sessionID, profile: profile, title: title, pinned: pinned, archived: archived, unread: unread)
            } catch GatewayError.rejected(code: 409, _) {
                throw GatewayError.rejected(code: 409, message: "The chat changed meanwhile. Try again.")
            }
        }
    }

    private func updateRegularChatOnce(
        _ sessionID: String,
        profile: String = "default",
        title: String? = nil,
        pinned: Bool? = nil,
        archived: Bool? = nil,
        unread: Bool? = nil
    ) async throws {
        let fence = try await mutationFence(for: sessionID, profile: profile)
        try await updateRegularChat(sessionID, profile: profile, title: title, pinned: pinned, archived: archived, unread: unread, fence: fence)
    }

    /// Notes a chat as read, but only if it is still on screen as far as it goes. The fence
    /// is taken first and `stillShown` asked after it, so anything said before the fence is
    /// seen by that check and anything said after it makes the gateway refuse the write:
    /// Hermes counts a chat read up to the moment of the write, not to a time given. Not
    /// asked again on a conflict. False when nothing was written. A gateway without the
    /// fence writes as before.
    public func markRegularChatRead(
        _ sessionID: String, profile: String = "default", stillShown: @Sendable () async -> Bool
    ) async throws -> Bool {
        let fence = try await mutationFence(for: sessionID, profile: profile)
        guard await stillShown() else { return false }
        do {
            try await updateRegularChat(sessionID, profile: profile, title: nil, pinned: nil, archived: nil, unread: false, fence: fence)
        } catch GatewayError.rejected(code: 409, _) {
            return false
        }
        return true
    }

    private func updateRegularChat(
        _ sessionID: String, profile: String, title: String?, pinned: Bool?, archived: Bool?, unread: Bool?,
        fence: (requestID: String, revision: Int, generation: Int?)?
    ) async throws {
        var body: [String: JSONValue] = ["profile": .string(profile)]
        if let title { body["title"] = .string(title) }
        if let pinned { body["pinned"] = .bool(pinned) }
        if let archived { body["archived"] = .bool(archived) }
        if let unread { body["unread"] = .bool(unread) }
        if let fence {
            body["request_id"] = .string(fence.requestID)
            body["expected_revision"] = .number(Double(fence.revision))
            if let generation = fence.generation {
                body["expected_generation"] = .number(Double(generation))
            }
        }
        let id = Self.escapedSessionID(sessionID)
        let result = try await sendHTTP(
            "PATCH",
            "/api/sessions/\(id)",
            query: ["profile": profile],
            body: .object(body),
            profile: profile,
            as: "sessions.update"
        )
        guard result != nil else { throw GatewayError.unsupported(method: "sessions.update") }
    }

    /// Deletes a stored regular chat on `profile` via fenced HTTP DELETE.
    public func deleteRegularChat(_ sessionID: String, profile: String = "default") async throws {
        // The chat moving on between the fence and the delete refuses it: asked once more
        // with a fresh fence, as a rename is.
        do {
            try await deleteRegularChatOnce(sessionID, profile: profile)
        } catch GatewayError.rejected(code: 409, _) {
            do {
                try await deleteRegularChatOnce(sessionID, profile: profile)
            } catch GatewayError.rejected(code: 409, _) {
                throw GatewayError.rejected(code: 409, message: "The chat changed meanwhile. Try again.")
            }
        }
    }

    private func deleteRegularChatOnce(_ sessionID: String, profile: String) async throws {
        let fence: (requestID: String, revision: Int, generation: Int?)?
        do {
            fence = try await mutationFence(for: sessionID, profile: profile)
        } catch GatewayError.rejected(code: 404, _) {
            // Already gone, which is what was asked: Hermes takes such a delete as done too.
            return
        }
        var query: [String: String] = ["profile": profile]
        if let fence {
            query["request_id"] = fence.requestID
            query["expected_revision"] = String(fence.revision)
            if let generation = fence.generation {
                query["expected_generation"] = String(generation)
            }
        }
        let id = Self.escapedSessionID(sessionID)
        let result = try await sendHTTP(
            "DELETE",
            "/api/sessions/\(id)",
            query: query,
            profile: profile,
            as: "sessions.delete"
        )
        guard result != nil else { throw GatewayError.unsupported(method: "sessions.delete") }
    }

    /// Forks a stored regular chat into a new independent conversation.
    public func branchRegularChat(_ sessionID: String, profile: String = "default") async throws -> LiveChat {
        let kind = await interfaceKindOnceGreeted()
        await questionsAdvertised()
        if usesSessionAuthority {
            let resumed = try await request("session.resume", .object([
                "session_id": .string(sessionID),
                "profile": .string(profile),
                "omit_messages": .bool(true),
                "source": .string(kind),
            ]), timeout: .seconds(90))
            guard let liveID = resumed["session_id"]?.stringValue, !liveID.isEmpty,
                  let revision = resumed["revision"]?.numberValue,
                  let generation = resumed["execution_generation"]?.numberValue
            else {
                throw GatewayError.unexpectedReply(method: "session.resume")
            }
            let result = try await request("session.mutate", .object([
                "session_id": .string(liveID),
                "profile": .string(profile),
                "request_id": .string(UUID().uuidString),
                "expected_revision": .number(revision),
                "expected_generation": .number(generation),
                "operation": .string("branch"),
                "payload": .object([:]),
            ]), timeout: .seconds(90))
            let branched = result["branched_session_id"]?.stringValue
                ?? result["stored_session_id"]?.stringValue
                ?? result["session_id"]?.stringValue
            guard let branched, !branched.isEmpty else {
                throw GatewayError.unexpectedReply(method: "session.mutate")
            }
            return LiveChat(sessionID: branched, storedID: branched)
        }
        let result = try await outOfSync("session.branch_stored") {
            try await request("session.branch_stored", .object([
                "parent_session_id": .string(sessionID),
                "profile": .string(profile),
                "source": .string(kind),
                "idempotency_key": .string(UUID().uuidString),
            ]), timeout: .seconds(90))
        }
        guard let liveID = result["session_id"]?.stringValue, !liveID.isEmpty else {
            throw GatewayError.unexpectedReply(method: "session.branch_stored")
        }
        let stored = result["stored_session_id"]?.stringValue
        return LiveChat(sessionID: liveID, storedID: stored?.isEmpty == false ? stored : liveID)
    }

    /// Switches the model for one open regular chat session without modifying profile defaults.
    public func setSessionModel(
        _ choice: ModelChoice,
        in chat: LiveChat,
        profile: String = "default",
        confirmed: Bool = false,
        confirmToken: String? = nil
    ) async throws -> SessionModelChange {
        if usesSessionAuthority {
            guard let fence = try await rewindFence(in: chat, profile: profile) else {
                throw GatewayError.unexpectedReply(method: "session.mutate")
            }
            var payload: [String: JSONValue] = [
                "model": .string(choice.model),
                "provider": .string(choice.provider),
            ]
            if confirmed, let confirmToken {
                payload["confirm"] = .string(confirmToken)
            }
            let result = try await request("session.mutate", .object([
                "session_id": .string(chat.sessionID),
                "profile": .string(profile),
                "request_id": .string(UUID().uuidString),
                "expected_revision": .number(fence.revision),
                "expected_generation": .number(fence.generation),
                "operation": .string("model"),
                "payload": .object(payload),
            ]), timeout: .seconds(60))
            if result["status"]?.stringValue == "confirmation_required" || result["confirm_required"] == .bool(true) {
                let message = result["confirm_message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .needsConfirming(message: message, token: result["confirm"]?.stringValue)
            }
            return .saved
        }
        var params: [String: JSONValue] = [
            "session_id": .string(chat.sessionID),
            "profile": .string(profile),
            "key": .string("model"),
            "value": .string("\(choice.model) --provider \(choice.provider) --session"),
        ]
        if confirmed { params["confirm_expensive_model"] = .bool(true) }
        let result = try await outOfSync("config.set") {
            try await request("config.set", .object(params), timeout: .seconds(60))
        }
        if result["confirm_required"] == .bool(true), !confirmed {
            let message = result["confirm_message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .needsConfirming(message: message, token: nil)
        }
        return .saved
    }

    /// Reads the reasoning effort active on an open regular chat session.
    public func sessionReasoning(in chat: LiveChat, profile: String = "default") async throws -> ReasoningLevel? {
        let result = try await outOfSync("config.get") {
            try await request("config.get", .object([
                "session_id": .string(chat.sessionID),
                "profile": .string(profile),
                "key": .string("reasoning"),
            ]))
        }
        return result["value"]?.stringValue.flatMap(ReasoningLevel.init(word:))
    }

    /// Sets the reasoning effort for one open regular chat session without touching profile defaults.
    public func setSessionReasoning(_ level: ReasoningLevel, in chat: LiveChat, profile: String = "default") async throws {
        if usesSessionAuthority {
            guard let fence = try await rewindFence(in: chat, profile: profile) else {
                throw GatewayError.unexpectedReply(method: "session.mutate")
            }
            _ = try await request("session.mutate", .object([
                "session_id": .string(chat.sessionID),
                "profile": .string(profile),
                "request_id": .string(UUID().uuidString),
                "expected_revision": .number(fence.revision),
                "expected_generation": .number(fence.generation),
                "operation": .string("reasoning"),
                "payload": .object(["effort": .string(level.rawValue)]),
            ]))
            return
        }
        _ = try await outOfSync("config.set") {
            try await request("config.set", .object([
                "session_id": .string(chat.sessionID),
                "profile": .string(profile),
                "key": .string("reasoning"),
                "value": .string(level.rawValue),
                "scope": .string("session"),
            ]))
        }
    }
}
