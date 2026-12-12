import Foundation

/// A bot's seat in a group chat. Hermes fixes a group's members when it is made.
public struct GroupMember: Sendable, Equatable, Identifiable {
    /// The seat's id within the group, which messages and work are named by.
    public let id: String
    /// The bot on the gateway.
    public let profile: String
    /// What it answers to when addressed with an @.
    public let handle: String
    public let displayName: String

    public init(id: String, profile: String, handle: String, displayName: String = "") {
        self.id = id
        self.profile = profile
        self.handle = handle
        self.displayName = displayName
    }

    init?(_ value: JSONValue) {
        guard let profile = value["profile"]?.stringValue, !profile.isEmpty else { return nil }
        self.profile = profile
        id = value["member_id"]?.stringValue ?? profile
        handle = value["handle"]?.stringValue ?? profile
        displayName = value["display_name"]?.stringValue ?? ""
    }

    /// The seat as `groups.create` takes it: a bot on this gateway, seated under its own id.
    /// The main bot answers to `hermes` unless another bot has that id, as in `Bot`'s messages.
    public static func seat(for bot: Bot, among bots: [Bot]) -> GroupMember {
        let handle = bot.isDefault && !bots.contains(where: { $0.id == "hermes" }) ? "hermes" : bot.id
        return GroupMember(id: bot.id, profile: bot.id, handle: handle, displayName: String(bot.title.prefix(64)))
    }

    var json: JSONValue {
        var row: [String: JSONValue] = [
            "member_id": .string(id), "profile": .string(profile), "handle": .string(handle),
            "target": .object(["kind": .string("local"), "profile": .string(profile)]),
        ]
        if !displayName.isEmpty { row["display_name"] = .string(displayName) }
        return .object(row)
    }
}

/// A group chat: Hermes's hosted room, a named set of bots the person talks to together
/// (`Room` in the contract, `gateway/hosted_rooms.py`).
public struct GroupChat: Sendable, Equatable, Identifiable {
    public let id: String
    public private(set) var name: String
    public let members: [GroupMember]
    /// How far its log goes. Grows with everything said or done in it.
    public let latestSeq: Int
    public let updatedAt: Date?

    public init(id: String, name: String, members: [GroupMember], latestSeq: Int = 0, updatedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.members = members
        self.latestSeq = latestSeq
        self.updatedAt = updatedAt
    }

    init?(_ value: JSONValue) {
        guard let id = value["room_id"]?.stringValue, !id.isEmpty, value["disbanded_at"]?.numberValue == nil else { return nil }
        self.id = id
        name = value["name"]?.stringValue ?? ""
        if case .array(let rows)? = value["members"] { members = rows.compactMap(GroupMember.init) } else { members = [] }
        latestSeq = Int(value["latest_seq"]?.numberValue ?? 0)
        updatedAt = value["updated_at"]?.numberValue.map(Date.init(timeIntervalSince1970:))
    }

    public func named(_ name: String) -> GroupChat {
        var group = self
        group.name = name
        return group
    }
}

/// One entry of a group's log (`RoomEvent`).
public struct GroupEvent: Sendable, Equatable, Identifiable {
    public let seq: Int
    public let id: String
    public let kind: String
    /// Who it is from: `user`, `member` or `gateway`, and for a member its seat.
    public let actorKind: String
    public let actorID: String
    public let payload: JSONValue
    public let date: Date?

    public init(seq: Int, id: String, kind: String, actorKind: String, actorID: String, payload: JSONValue, date: Date? = nil) {
        self.seq = seq
        self.id = id
        self.kind = kind
        self.actorKind = actorKind
        self.actorID = actorID
        self.payload = payload
        self.date = date
    }

    init?(_ value: JSONValue) {
        guard let seq = value["seq"]?.numberValue, let kind = value["kind"]?.stringValue else { return nil }
        self.seq = Int(seq)
        self.kind = kind
        id = value["event_id"]?.stringValue ?? "seq-\(Int(seq))"
        actorKind = value["actor"]?["kind"]?.stringValue ?? ""
        actorID = value["actor"]?["id"]?.stringValue ?? ""
        payload = value["payload"] ?? .object([:])
        date = value["created_at"]?.numberValue.map(Date.init(timeIntervalSince1970:))
    }

    public var text: String { payload["text"]?.stringValue ?? "" }
    /// The seat a member's message, or a turn that ended, belongs to.
    public var memberID: String? {
        kind == "message.member" && actorKind == "member" ? actorID : payload["member_id"]?.stringValue
    }
}

/// Leave a bot in a group is waiting for (`pending_actions` rows of kind `approval`).
public struct GroupApproval: Sendable, Equatable, Identifiable {
    public let memberID: String
    public let taskID: String
    public let generation: Int
    public let requestID: String
    /// The command asked about. Empty where the gateway sent a tool's label in its place
    /// (`<tool> (…)`), which names no command: the description is then what is asked.
    public let command: String
    public let description: String
    /// Allow once may be offered: the request is this very one and shows what it would do, a
    /// real command or the description a tool's label stands for. A description with no
    /// command or label, or a label with no description, allows nothing
    /// (`canonicalApprovalPreview` in Hermes's own app).
    public let canAllow: Bool
    /// Hermes offers Allow once for it at all (`choices` holds `once`). False for a request
    /// that may only be denied, whatever it shows.
    public let offersOnce: Bool
    /// Hermes offers Deny for it: true unless it names its choices and leaves deny out.
    public let offersDeny: Bool

    public var id: String { "\(memberID)/\(taskID)/\(generation)/\(requestID)" }

    public init(memberID: String, taskID: String, generation: Int, requestID: String, command: String, description: String, canAllow: Bool = true, offersOnce: Bool = true, offersDeny: Bool = true) {
        self.offersOnce = offersOnce
        self.offersDeny = offersDeny
        self.memberID = memberID
        self.taskID = taskID
        self.generation = generation
        self.requestID = requestID
        self.command = command
        self.description = description
        self.canAllow = canAllow
    }

    init?(_ value: JSONValue) {
        guard value["kind"]?.stringValue == "approval",
              let member = value["member_id"]?.stringValue, let task = value["task_id"]?.stringValue,
              let generation = value["execution_generation"]?.numberValue,
              let request = value["request_id"]?.stringValue, !request.isEmpty else { return nil }
        memberID = member
        taskID = task
        self.generation = Int(generation)
        requestID = request
        // As Hermes's own app reads it (`canonicalApprovalPreview`): a label in angle brackets
        // names no command, and its description is then what is asked.
        let said = value["approval"]?["command"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isLabel = said.wholeMatch(of: /<[^>]+> \(.*/.dotMatchesNewlines()) != nil
        command = isLabel ? "" : said
        description = value["approval"]?["description"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // What is shown must be this request's own: ids inside it, where given, are its id.
        let inner = [value["approval"]?["request_id"]?.stringValue, value["approval"]?["prompt_id"]?.stringValue]
        let isThisRequest = inner.allSatisfy { $0 == nil || $0 == "" || $0 == request }
        // And Hermes must offer it, in so many words, as its own app asks: the gateway names
        // the choices of every request (`_report_pending_action`), and one with deny alone,
        // or none named, is not to be allowed.
        var offered = false
        var deny = true
        if case .array(let choices)? = value["approval"]?["choices"] {
            offered = choices.contains(.string("once"))
            deny = choices.isEmpty || choices.contains(.string("deny"))
        }
        offersOnce = offered
        offersDeny = deny
        canAllow = offersOnce && isThisRequest && (!command.isEmpty || (isLabel && !description.isEmpty))
    }
}

/// What a group's bots are doing just now (`RoomDriverStatus`).
public struct GroupStatus: Sendable, Equatable {
    public struct Work: Sendable, Equatable {
        public let memberID: String
        /// `queued`, `running` or `stopping`.
        public let status: String
        public let tool: String?

        public init(memberID: String, status: String, tool: String? = nil) {
            self.memberID = memberID
            self.status = status
            self.tool = tool
        }
    }

    public var isWorking = false
    public var work: [Work] = []
    public var approvals: [GroupApproval] = []
    public var lastError: String?
    /// The gateway tells this connection when the group moves (`change_events`). One reached
    /// through a gateway that only forwards to the group's owner does not, and is asked.
    public var tellsOfChanges = false
    /// The group's settings, where the gateway keeps any: who answers. Nil where it keeps none.
    public var settings: GroupSettings?
    /// Hermes can pick who answers by itself here (`routing_modes` has `auto`).
    public var canPickAutomatically = false
    /// How often one discussion may be continued past its cap; none where the gateway does not say.
    public var mostContinues = 0

    public init(isWorking: Bool = false, work: [Work] = [], approvals: [GroupApproval] = [], lastError: String? = nil) {
        self.isWorking = isWorking
        self.work = work
        self.approvals = approvals
        self.lastError = lastError
    }

    init(_ value: JSONValue?) {
        guard let value else { return }
        isWorking = value["working"] == .bool(true)
        if case .array(let rows)? = value["member_activity"] {
            work = rows.compactMap { row in
                guard let member = row["member_id"]?.stringValue, let status = row["status"]?.stringValue else { return nil }
                return Work(memberID: member, status: status, tool: row["tool"]?.stringValue)
            }
        }
        if case .array(let rows)? = value["pending_actions"] { approvals = rows.compactMap(GroupApproval.init) }
        lastError = value["last_error"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if case .array(let modes)? = value["routing_modes"] { canPickAutomatically = modes.contains(.string("auto")) }
        mostContinues = value["max_continues"]?.numberValue.flatMap { $0 >= 0 ? Int(exactly: $0) : nil } ?? 0
    }
}

/// What the gateway says about group chats (`groups.capabilities`).
public struct GroupSupport: Sendable, Equatable {
    /// The bots that may be seated, where the gateway says; nil where it does not, and then
    /// any bot may be offered.
    public let seatable: Set<String>?
    /// Whether the gateway runs the bots of a group. Without it a group can be read but
    /// nothing said in it is answered.
    public let runsGroups: Bool
    /// What else the gateway says it can do with a group: say who answers, go on past a
    /// discussion's cap, and take and give files.
    public var setsRouting = false
    public var continues = false
    public var takesFiles = false
    public var givesFiles = false
    /// Hermes's own limits (`MIN_DISCUSSION_MEMBERS`, `MAX_DISCUSSION_MEMBERS`).
    public static let fewestMembers = 2
    public static let mostMembers = 6
}

extension GatewayClient {
    /// Whether this gateway has group chats, and which bots may sit in one. A gateway without
    /// them answers `unsupported`.
    public func groupSupport() async throws -> GroupSupport {
        let result = try await request("groups.capabilities")
        var methods: Set<String> = []
        if case .array(let names)? = result["methods"] { methods = Set(names.compactMap(\.stringValue)) }
        guard methods.isSuperset(of: ["groups.list", "groups.log", "groups.send", "groups.create"]) else {
            throw GatewayError.unsupported(method: "groups.send")
        }
        var seatable: Set<String>?
        if case .array(let names)? = result["seatable_profiles"] { seatable = Set(names.compactMap(\.stringValue)) }
        var support = GroupSupport(seatable: seatable, runsGroups: result["driver"] == .bool(true))
        support.setsRouting = methods.contains("groups.context")
        support.continues = methods.contains("groups.continue")
        support.takesFiles = methods.contains("groups.attachment.upload")
        support.givesFiles = methods.contains("groups.attachment.download")
        return support
    }

    /// Every group chat on the gateway that has not been deleted.
    public func groupChats() async throws -> [GroupChat] { try await groupList().groups }

    /// The same, saying whether the list came in more than one page: Hermes pages it by
    /// offset, newest first, so a group that moves up between two pages can be left out of
    /// both, or come twice (and is then taken once).
    public func groupList() async throws -> (groups: [GroupChat], inPages: Bool) {
        var all: [GroupChat] = []
        var listed: Set<String> = []
        var offset = 0
        var pages = 0
        while true {
            let result = try await request("groups.list", .object(["limit": .number(100), "offset": .number(Double(offset))]))
            // A page that is not one is no list: taken for one, it would say groups are gone.
            guard case .array(let rows)? = result["rooms"] else { throw GatewayError.unexpectedReply(method: "groups.list") }
            pages += 1
            all += rows.compactMap(GroupChat.init).filter { listed.insert($0.id).inserted }
            // The gateway's own word on where to go on from; the list ends when it gives none.
            guard let next = result["next_offset"]?.numberValue else { break }
            // More was promised from a place that did not move: not a whole list.
            guard Int(next) > offset else { throw GatewayError.unexpectedReply(method: "groups.list") }
            offset = Int(next)
        }
        return (all, pages > 1)
    }

    /// The groups that have been deleted, as long as the gateway remembers them.
    public func endedGroups() async throws -> Set<String> {
        var ended: Set<String> = []
        var offset = 0
        while true {
            let place = Double(offset)
            let result = try await outOfSync("groups.list") {
                try await request("groups.list", .object(["limit": .number(100), "offset": .number(place), "include_disbanded": .bool(true)]))
            }
            guard case .array(let rows)? = result["rooms"] else { throw GatewayError.unexpectedReply(method: "groups.list") }
            for row in rows where row["disbanded_at"]?.numberValue != nil {
                if let id = row["room_id"]?.stringValue { ended.insert(id) }
            }
            guard let next = result["next_offset"]?.numberValue.flatMap({ Int(exactly: $0) }) else { return ended }
            guard next > offset else { throw GatewayError.unexpectedReply(method: "groups.list") }
            offset = next
        }
    }

    /// A group as it now is, with what its bots are doing.
    public func groupState(_ id: String) async throws -> (group: GroupChat?, status: GroupStatus) {
        let result = try await request("groups.state", .object(["room_id": .string(id)]))
        var status = GroupStatus(result["driver_status"])
        status.tellsOfChanges = result["change_events"] == .bool(true)
        status.settings = GroupSettings(result["context"])
        return (result["room"].flatMap(GroupChat.init), status)
    }

    /// A group's log after `seq`, oldest first, read to its end: the gateway pages it by
    /// count and by size, so a page may be short of what was asked for with more to come.
    public func groupEvents(_ id: String, after seq: Int = 0) async throws -> [GroupEvent] {
        var events: [GroupEvent] = []
        var since = seq
        // To the end, however many pages: each must move the place on, so it ends.
        while true {
            let result = try await request("groups.log", .object([
                "room_id": .string(id), "since_seq": .number(Double(since)), "limit": .number(500),
            ]))
            guard case .array(let rows)? = result["events"] else { throw GatewayError.unexpectedReply(method: "groups.log") }
            events += rows.compactMap(GroupEvent.init)
            guard result["has_more"] == .bool(true) else { return events }
            // The place to go on from: the gateway's, or the last entry read.
            let cursor = result["cursor"]?.numberValue.map(Int.init) ?? events.last?.seq ?? since
            // More was promised from a place that did not move: not a log read to its end.
            guard cursor > since else { throw GatewayError.unexpectedReply(method: "groups.log") }
            since = cursor
        }
    }

    /// Makes a group of these bots. `id` is the app's own, so asking again with it after no
    /// answer came makes no second group.
    public func makeGroup(id: String, name: String, members: [GroupMember]) async throws -> GroupChat {
        let result = try await request("groups.create", .object([
            "room_id": .string(id), "name": .string(name), "members": .array(members.map(\.json)),
        ]), timeout: .seconds(60))
        guard let group = result["room"].flatMap(GroupChat.init) else {
            throw GatewayError.rejected(code: 0, message: "The gateway did not say what it made.")
        }
        return group
    }

    /// Says something in a group. `eventID` is the app's own for this message, so sending it
    /// again after no answer came says it once. Each message starts a thread of its own, as
    /// Hermes's app has it (`canonical-group-send.ts`).
    /// A refusal that says nothing of the message was taken in throws `GroupNotSaid`. Any
    /// other refusal leaves that unknown: a gateway that forwards to the group's owner
    /// answers with an error when the owner's answer is lost, though the owner has it.
    @discardableResult
    public func say(_ text: String, with files: [GroupFile] = [], inGroup id: String, eventID: String) async throws -> GroupEvent? {
        do {
            var payload: [String: JSONValue] = ["text": .string(text), "thread_id": .string(eventID)]
            // Files already handed over, named by the gateway's own ids for them.
            if !files.isEmpty { payload["attachments"] = .array(files.map(\.json)) }
            let result = try await requestWithReason("groups.send", .object([
                "room_id": .string(id), "event_id": .string(eventID), "payload": .object(payload),
            ]), timeout: .seconds(60))
            return result["event"].flatMap(GroupEvent.init)
        } catch let rejection as Rejection {
            if rejection.admitted == false { throw GroupNotSaid(message: rejection.message) }
            throw GatewayError.rejected(code: rejection.code, message: rejection.message)
        }
    }

    /// The gateway refused a message and said none of it was taken in (`admitted: false`).
    public struct GroupNotSaid: Error, Sendable, Equatable {
        public let message: String
    }

    public func renameGroup(_ id: String, to name: String) async throws -> GroupChat? {
        let result = try await request("groups.rename", .object([
            "room_id": .string(id), "event_id": .string(UUID().uuidString.lowercased()), "name": .string(name),
        ]))
        return result["room"].flatMap(GroupChat.init)
    }

    /// Deletes a group for good (Hermes's "disband"). Its bots are stopped.
    public func deleteGroup(_ id: String) async throws {
        _ = try await request("groups.disband", .object([
            "room_id": .string(id), "cancel_id": .string(UUID().uuidString.lowercased()),
        ]), timeout: .seconds(60))
    }

    /// Stops whatever the group's bots are doing.
    public func stopGroup(_ id: String) async throws {
        _ = try await request("groups.stop", .object([
            "room_id": .string(id), "cancel_id": .string(UUID().uuidString.lowercased()),
        ]))
    }

    /// Answers leave a bot in a group asked for. A group takes only once or no.
    public func answer(_ approval: GroupApproval, inGroup id: String, allow: Bool) async throws {
        _ = try await request("groups.approve", .object([
            "room_id": .string(id), "member_id": .string(approval.memberID), "task_id": .string(approval.taskID),
            "execution_generation": .number(Double(approval.generation)),
            "choice": .string(allow ? "once" : "deny"), "request_id": .string(approval.requestID),
        ]))
    }
}

/// Naming a group's bots with an @, as Hermes routes by: a message that names bots goes to
/// them, `@all` and `@everyone` to every bot, and one that names none wherever the group's
/// routing sends it (`gateway/hosted_room_router.py`). A name is read as Hermes reads it
/// (`_MENTION_RE` in `gateway/hosted_room_discussion.py`): an @, a letter or digit, then
/// letters, digits, `.`, `_`, `:` and `-`, and the whole of that must be a handle, whatever
/// its capitals. So `@garden,` names Garden and `@garden:` or `@garden.` names no one.
public enum GroupMention {
    /// Hermes's words for the whole group.
    public static let everyone = "all"

    /// The name an @ at the start of `text` opens, as Hermes would read it.
    static func name(opening text: Substring) -> Substring? {
        guard text.first == "@" else { return nil }
        let rest = text.dropFirst()
        guard let first = rest.first, first.isASCII, first.isLetter || first.isNumber else { return nil }
        return rest.prefix(while: isHandle)
    }

    /// The bot a message is said to, where it opens by naming another of the group's bots.
    public static func addressed(by text: String, in group: GroupChat, from memberID: String) -> GroupMember? {
        guard let name = name(opening: text.drop(while: \.isWhitespace))?.lowercased() else { return nil }
        return group.members.first { $0.handle.lowercased() == name && $0.id != memberID }
    }

    /// What is being typed after an @ at the end of the box, or nil when no name is being
    /// typed there: the @ starts the box or follows a space, and only a handle's characters
    /// follow it.
    public static func typing(in draft: String) -> String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex, !draft[draft.index(before: at)].isWhitespace { return nil }
        let after = draft[draft.index(after: at)...]
        guard after.isEmpty || name(opening: draft[at...]).map({ $0.count == after.count }) == true else { return nil }
        return String(after)
    }

    /// The handles that answer to what is typed, the group's bots in their order and then
    /// everyone: by the start of the handle or of the name it goes by.
    public static func choices(for typed: String, in group: GroupChat, name: (GroupMember) -> String) -> [String] {
        let typed = typed.lowercased()
        var found = group.members.filter {
            typed.isEmpty || $0.handle.lowercased().hasPrefix(typed) || name($0).lowercased().hasPrefix(typed)
        }.map(\.handle)
        if everyone.hasPrefix(typed) || "everyone".hasPrefix(typed) { found.append(everyone) }
        return found
    }

    /// The box with the name being typed finished as `handle`, and a space after it.
    public static func finish(_ draft: String, with handle: String) -> String {
        guard typing(in: draft) != nil, let at = draft.lastIndex(of: "@") else { return draft }
        return draft[..<at] + "@\(handle) "
    }

    private static func isHandle(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "._:-".contains(character))
    }
}
