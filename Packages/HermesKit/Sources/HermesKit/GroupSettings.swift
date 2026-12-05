import Foundation

/// Who answers something said in a group that names none of its bots (`routing` in the
/// room's settings, `session_rules/hosted_rooms.py`).
public enum GroupRouting: Sendable, Equatable, Hashable {
    /// Every bot takes a turn: what Hermes gives a new group.
    case everyone
    /// Hermes picks, with a quick call to a model.
    case automatic
    /// One of the group's bots decides who takes it.
    case lead(memberID: String)
}

/// A group's settings (`groups.state`'s `context`). The purpose and notes are Hermes's own
/// app's to edit; they are kept here only to be sent back as they were, since a save takes
/// all of it.
public struct GroupSettings: Sendable, Equatable {
    public var purpose = ""
    public var notes = ""
    public var routing = GroupRouting.everyone

    public init(purpose: String = "", notes: String = "", routing: GroupRouting = .everyone) {
        self.purpose = purpose
        self.notes = notes
        self.routing = routing
    }

    init?(_ value: JSONValue?) {
        guard case .object = value, let value else { return nil }
        purpose = value["purpose"]?.stringValue ?? ""
        notes = value["notes"]?.stringValue ?? ""
        switch (value["routing"]?.stringValue, value["lead_member_id"]?.stringValue) {
        case ("lead", let lead?) where !lead.isEmpty: routing = .lead(memberID: lead)
        case ("auto", _): routing = .automatic
        default: routing = .everyone
        }
    }
}

/// A file that goes with something said in a group (`attachments` in a message's payload):
/// the gateway's own id for it and what it is. Its bytes are asked for apart.
public struct GroupFile: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    /// `image`, `pdf` or `file`.
    public let kind: String
    public let name: String
    public let mime: String
    public let size: Int?

    public init(id: String, kind: String, name: String, mime: String, size: Int? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.mime = mime
        self.size = size
    }

    init?(_ value: JSONValue) {
        guard let id = value["attachment_id"]?.stringValue, !id.isEmpty, let name = value["name"]?.stringValue else { return nil }
        self.id = id
        self.name = name
        kind = value["kind"]?.stringValue ?? "file"
        mime = value["mime"]?.stringValue ?? "application/octet-stream"
        // A size that is no whole number of bytes is not known.
        size = value["size"]?.numberValue.flatMap { $0 >= 0 ? Int(exactly: $0) : nil }
    }

    public var isPicture: Bool { kind == "image" }

    /// As a message names it when it is said (`validate_manifest`): these fields and no more.
    var json: JSONValue {
        var row: [String: JSONValue] = ["attachment_id": .string(id), "kind": .string(kind), "name": .string(name), "mime": .string(mime)]
        if let size { row["size"] = .number(Double(size)) }
        return .object(row)
    }

    /// What Hermes takes a file for, by its type (`kindFor` in its own app).
    public static func kind(forMime mime: String) -> String {
        if mime.hasPrefix("image/") { return "image" }
        return mime == "application/pdf" ? "pdf" : "file"
    }

    /// The type to hand a file over as. Hermes refuses a file whose bytes are not what its
    /// type says (`_validate_mime_and_kind`): a picture must be the very kind named, a PDF a
    /// PDF, and text must read as UTF-8. Anything that would fail goes as plain bytes, which
    /// it takes as they are.
    public static func typeToDeclare(_ mime: String, for data: Data) -> String {
        let plain = "application/octet-stream"
        func opens(_ bytes: [UInt8]) -> Bool { data.starts(with: bytes) }
        if mime.hasPrefix("image/") {
            let sniffed: String? =
                opens([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) ? "image/png"
                : opens([0xFF, 0xD8, 0xFF]) ? "image/jpeg"
                : opens(Array("GIF87a".utf8)) || opens(Array("GIF89a".utf8)) ? "image/gif"
                : opens(Array("BM".utf8)) ? "image/bmp"
                : data.count >= 12 && opens(Array("RIFF".utf8)) && data.dropFirst(8).starts(with: Array("WEBP".utf8)) ? "image/webp"
                : nil
            return sniffed == mime ? mime : plain
        }
        if mime == "application/pdf" { return opens(Array("%PDF-".utf8)) ? mime : plain }
        if mime.hasPrefix("text/") {
            return !data.contains(0) && String(data: data, encoding: .utf8) != nil ? mime : plain
        }
        return mime
    }

    /// Most that may go with one message, and the size of each and of all (`session_rules/hosted_attachments.py`).
    public static let mostPerMessage = 8
    public static let mostBytes = 15_000_000
    public static let mostBytesPerMessage = 25_000_000
}

extension GroupEvent {
    /// The files that came with a message.
    public var files: [GroupFile] {
        guard case .array(let rows)? = payload["attachments"] else { return [] }
        return rows.compactMap(GroupFile.init)
    }

    /// The message of the person's that a bot's turn, a routing or a pause belongs to.
    public var discussionID: String? { payload["discussion_event_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } }

    /// The bots' talk among themselves stopped at its cap (`room.activity`, `bounded`).
    public var isPause: Bool { kind == "room.activity" && payload["status"]?.stringValue == "bounded" }
}

/// Where a group's bots stopped talking among themselves because they reached Hermes's cap
/// on a discussion, and whether it can still be continued.
public enum GroupPause {
    /// The pauses in a log that Continue still means something for, by the pause's place:
    /// those nothing has moved on since. A Stop ends every pause before it; a Continue or a
    /// later pause ends its own discussion's; something new said by the person in its
    /// thread ends that thread's; and a discussion can be continued only so many times.
    /// As Hermes's own app reads them (`pausedDiscussions` in `canonical-group-routed.tsx`).
    public static func open(in events: [GroupEvent], mostContinues: Int) -> Set<Int> {
        let ordered = events.sorted { $0.seq < $1.seq }
        var grants: [String: Int] = [:]
        var sourceSeq: [String: Int] = [:]
        var lastOfPersonInThread: [String: Int] = [:]
        var lastStop = 0
        for event in ordered {
            if event.kind == "room.continued", let discussion = event.discussionID { grants[discussion, default: 0] += 1 }
            if event.kind == "room.stop_requested" { lastStop = event.seq }
            if event.kind == "message.user" {
                sourceSeq[event.id] = event.seq
                if let thread = event.payload["thread_id"]?.stringValue { lastOfPersonInThread[thread] = event.seq }
            }
        }
        var open: Set<Int> = []
        var laterDiscussions: Set<String> = []
        var laterThreads: Set<String> = []
        var laterStop = false
        for event in ordered.reversed() {
            let discussion = event.discussionID
            let thread = event.payload["thread_id"]?.stringValue ?? ""
            if event.isPause, let discussion {
                let moved = laterStop || laterDiscussions.contains(discussion) || (!thread.isEmpty && laterThreads.contains(thread))
                let source = sourceSeq[discussion] ?? event.seq
                let fenced = lastStop > source || (!thread.isEmpty && (lastOfPersonInThread[thread] ?? 0) > source)
                if !moved, !fenced, grants[discussion, default: 0] < mostContinues { open.insert(event.seq) }
            }
            if event.kind == "room.stop_requested" { laterStop = true }
            if let discussion, event.kind == "room.continued" || event.isPause { laterDiscussions.insert(discussion) }
            if event.kind == "message.user", !thread.isEmpty { laterThreads.insert(thread) }
        }
        return open
    }
}

extension GatewayClient {
    /// A group's settings, where the gateway keeps any.
    public func groupSettings(_ id: String) async throws -> GroupSettings? {
        GroupSettings(try await request("groups.state", .object(["room_id": .string(id)]))["context"])
    }

    /// Says who answers in a group. A save takes the whole of a group's settings, so the
    /// purpose and notes go back as `settings` has them.
    public func setRouting(_ routing: GroupRouting, inGroup id: String, keeping settings: GroupSettings) async throws {
        var params: [String: JSONValue] = [
            "room_id": .string(id), "event_id": .string(UUID().uuidString.lowercased()),
            "purpose": .string(settings.purpose), "notes": .string(settings.notes),
        ]
        switch routing {
        case .everyone:
            params["routing"] = .string("everyone")
            params["lead_member_id"] = .string("")
        case .automatic:
            params["routing"] = .string("auto")
            params["lead_member_id"] = .string("")
        case .lead(let member):
            params["routing"] = .string("lead")
            params["lead_member_id"] = .string(member)
        }
        _ = try await request("groups.context", .object(params))
    }

    /// Lets a group's bots go on with a discussion that stopped at its cap.
    public func continueGroup(_ id: String, discussion: String) async throws {
        _ = try await request("groups.continue", .object(["room_id": .string(id), "discussion_event_id": .string(discussion)]))
    }

    /// Hands a file to the gateway to go with the next thing said in a group. `uploadID` is
    /// the app's own, so asking again with it after no answer came keeps one copy.
    public func uploadToGroup(_ id: String, uploadID: String, name: String, mime: String, data: Data) async throws -> GroupFile {
        let mime = GroupFile.typeToDeclare(mime, for: data)
        let result = try await request("groups.attachment.upload", .object([
            "room_id": .string(id), "upload_id": .string(uploadID), "kind": .string(GroupFile.kind(forMime: mime)),
            "name": .string(name), "mime": .string(mime), "data_base64": .string(data.base64EncodedString()),
        ]), timeout: .seconds(120))
        guard let file = GroupFile(result) else { throw GatewayError.unexpectedReply(method: "groups.attachment.upload") }
        return file
    }

    /// A file that came with something said in a group.
    public func groupFile(_ file: String, of event: String, inGroup id: String) async throws -> Data {
        let result = try await request("groups.attachment.download", .object([
            "room_id": .string(id), "event_id": .string(event), "attachment_id": .string(file),
        ]), timeout: .seconds(120))
        // No more than Hermes lets a group's file be, with room to spare: a gateway that
        // sends more is not unpacked.
        guard let encoded = result["data_base64"]?.stringValue, encoded.utf8.count <= GroupFile.mostBytes * 2,
              let data = Data(base64Encoded: encoded) else {
            throw GatewayError.unexpectedReply(method: "groups.attachment.download")
        }
        return data
    }
}
