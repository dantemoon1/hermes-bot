import Foundation
import HermesKit

public struct MacLookup: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable, CaseIterable, Identifiable {
        case note, folder, messages, calendar, contacts, reminders
        public var id: String { rawValue }
        public var name: String {
            switch self {
            case .note: "Notes"
            case .folder: "Files"
            case .messages: "Messages"
            case .calendar: "Calendar"
            case .contacts: "Contacts"
            case .reminders: "Reminders"
            }
        }

        init?(term: String) {
            switch term.lowercased() {
            case "note", "notes": self = .note
            case "file", "files", "folder", "folders": self = .folder
            case "messages", "message", "imessage", "imessages": self = .messages
            case "calendar", "calendars": self = .calendar
            case "contact", "contacts": self = .contacts
            case "reminder", "reminders": self = .reminders
            default: return nil
            }
        }
    }

    public let source: Source
    public let words: String

    public private(set) var command: String?
    private var statusFlag: Bool?
    public var isStatus: Bool { statusFlag == true }
    public private(set) var start: String?
    public private(set) var end: String?
    public private(set) var limit: Int?
    public private(set) var filter: String?
    public private(set) var cwd: String?
    public private(set) var timeout: Int?
    public private(set) var action: String?
    public private(set) var payload: JSONValue?
    public private(set) var call: UUID?
    public private(set) var bot: String?

    /// True when this request runs a shell command, mutates state, or reads a direct file path
    /// outside Spotlight snippets (all of which require Full access).
    public var requiresFullAccess: Bool {
        if command != nil { return true }
        if source == .folder, let trimmed = filter?.trimmingCharacters(in: .whitespacesAndNewlines),
           trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            return true
        }
        guard let action, !action.isEmpty else { return false }
        return action != "read" && action != "list"
    }

    public init?(request: MacToolRequest, bot: String) {
        self.call = request.call
        self.bot = bot
        self.start = request.start
        self.end = request.end
        self.limit = request.limit
        self.filter = request.filter
        self.cwd = request.cwd
        self.timeout = request.timeout
        self.action = request.action
        self.payload = request.payload
        switch request.source.lowercased() {
        case "command":
            source = .folder
            command = request.query
            words = ""
        case "status":
            source = .folder
            statusFlag = true
            words = ""
        default:
            guard let mapped = Source(term: request.source) else { return nil }
            source = mapped
            words = request.query
        }
        guard valid else { return nil }
    }

    public init?(tool: String, query: String, call: UUID, bot: String) {
        self.init(request: MacToolRequest(source: tool, query: query, call: call), bot: bot)
    }

    init?(hostPayload object: [String: JSONValue]) {
        guard let source = object["source"]?.stringValue,
              let callText = object["call"]?.stringValue,
              let call = UUID(uuidString: callText),
              let profile = object["profile"]?.stringValue else { return nil }
        let query = object["query"]?.stringValue ?? ""
        let request = MacToolRequest(
            source: source,
            query: query,
            start: object["start"]?.stringValue,
            end: object["end"]?.stringValue,
            limit: object["limit"]?.intValue,
            filter: object["filter"]?.stringValue,
            cwd: object["cwd"]?.stringValue,
            timeout: object["timeout"]?.intValue,
            action: object["action"]?.stringValue,
            payload: object["payload"],
            call: call
        )
        self.init(request: request, bot: profile)
    }

    var valid: Bool {
        guard call != nil else { return false }
        if isStatus { return command == nil }
        if let command {
            let cwdOK = cwd.map { !$0.contains("\0") && $0.utf8.count <= 1024 } ?? true
            let timeoutOK = timeout.map { (1...90).contains($0) } ?? true
            return source == .folder && words.isEmpty && !command.contains("\0") &&
                !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                command.utf8.count <= 16_384 && cwdOK && timeoutOK
        }
        let wordsOK = words.count <= 512 && words.utf8.count <= 2048 &&
            !words.contains("\0") &&
            words.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        let startOK = start.map { $0.utf8.count <= 64 && !$0.contains("\0") } ?? true
        let endOK = end.map { $0.utf8.count <= 64 && !$0.contains("\0") } ?? true
        let limitOK = limit.map { (1...200).contains($0) } ?? true
        let filterOK = filter.map { $0.utf8.count <= 1024 && !$0.contains("\0") } ?? true
        let actionOK = action.map { ["read", "list", "create", "complete"].contains($0) } ?? true
        return wordsOK && startOK && endOK && limitOK && filterOK && actionOK
    }
}

public enum MacReply: Codable, Equatable, Sendable {
    case unshared, unreadable, toolOutput(String)
}

public struct MacHostInfo: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let fullAccess: Bool

    public init(id: String, name: String, fullAccess: Bool) {
        self.id = id
        self.name = name
        self.fullAccess = fullAccess
    }
}

/// Direct Hermes-to-Mac host RPC transport (`plugin.hermie-device.mac_host`).
@MainActor struct MacHostTransport {
    struct Unavailable: Error {}
    typealias Call = @MainActor (_ params: [String: JSONValue]) async throws -> JSONValue

    static let maxAnswerBytes = 65_536

    let scope: String
    let call: Call

    static func gateway(_ roster: RosterModel) async -> Self? {
        guard roster.phase == .loaded, let client = roster.webClient else { return nil }
        guard await client.sessionAuthorityOnceGreeted(), await client.installIsKnown,
              roster.phase == .loaded, roster.webClient === client,
              let key = await client.macAccessKey() else { return nil }
        let load = roster.loadCount
        return Self(scope: key) { [weak roster] params in
            @MainActor func check() async throws {
                guard await client.usesSessionAuthority, await client.macAccessKey() == key, roster?.loadCount == load,
                      roster?.phase == .loaded, roster?.webClient === client,
                      !Task.isCancelled else { throw Unavailable() }
            }
            try await check()
            var full = params
            full["profile"] = .string("default")
            let result = try await client.request("plugin.hermie-device.mac_host", .object(full), timeout: .seconds(5))
            try await check()
            guard result["ok"] == .bool(true) else { throw Unavailable() }
            return result
        }
    }

    func status() async throws -> [MacHostInfo] {
        let result = try await call(["action": .string("status")])
        guard case let .array(list)? = result["macs"] else { return [] }
        return list.compactMap { entry -> MacHostInfo? in
            guard let id = entry["id"]?.stringValue ?? entry["host_id"]?.stringValue,
                  let name = entry["name"]?.stringValue,
                  let fullAccess = entry["full_access"]?.boolValue else { return nil }
            return MacHostInfo(id: id, name: name, fullAccess: fullAccess)
        }
    }

    func heartbeat(hostID: String, callID: UUID) async throws -> Bool {
        let result = try await call([
            "action": .string("heartbeat"),
            "host_id": .string(hostID),
            "call": .string(callID.uuidString.uppercased())
        ])
        return result["cancelled"]?.boolValue == true
    }

    func poll(hostID: String, name: String, fullAccess: Bool) async throws -> MacLookup? {
        let result = try await call([
            "action": .string("poll"),
            "host_id": .string(hostID),
            "name": .string(name),
            "full_access": .bool(fullAccess)
        ])
        guard case let .object(request)? = result["request"] else { return nil }
        return MacLookup(hostPayload: request)
    }

    func reply(hostID: String, callID: UUID, answer: String, unshared: Bool = false) async throws {
        let trimmed = Self.fitAnswer(answer)
        var params: [String: JSONValue] = [
            "action": .string("reply"),
            "host_id": .string(hostID),
            "call": .string(callID.uuidString.uppercased()),
            "answer": .string(trimmed)
        ]
        if unshared { params["unshared"] = .bool(true) }
        _ = try await call(params)
    }

    func offline(hostID: String) async throws {
        _ = try await call([
            "action": .string("offline"),
            "host_id": .string(hostID)
        ])
    }

    static func fitAnswer(_ text: String, maxBytes: Int = maxAnswerBytes) -> String {
        if text.utf8.count <= maxBytes { return text }
        let suffix = "\n[Output shortened]"
        let budget = max(0, maxBytes - suffix.utf8.count)
        let scalars = Array(text.unicodeScalars)
        var lo = 0
        var hi = scalars.count
        var best = ""
        while lo <= hi {
            let mid = (lo + hi) / 2
            let candidate = String(String.UnicodeScalarView(scalars.prefix(mid)))
            if candidate.utf8.count <= budget {
                best = candidate
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best + suffix
    }
}
