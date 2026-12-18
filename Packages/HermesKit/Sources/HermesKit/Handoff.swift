import Foundation

/// One outgoing message_agent request, as far as the stored transcript proves it got.
/// A queued request may still fail. Even a settled turn need not have produced a reply.
public struct Handoff: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case attempted, queued, answered, finished, failed, cancelled, unknown
    }

    /// Without the @. Before acknowledgement this is only the name the bot asked for.
    public let handle: String
    public let status: Status
    /// The redundant process_complete row, only when every outcome in it is represented.
    public private(set) var noticeID: Int? = nil
    private let local: Bool
    private let confirmedProfile: String?

    /// A bare target can route to a peer or a relay. Only a successful local address
    /// resolution ("@handle", never "@handle on …") lets us open a chat on this gateway.
    public func recipient(among bots: [Bot]) -> Bot? {
        guard local else { return nil }
        // A later roster can give @hermes to a different bot. A completed
        // single-target delivery records which profile actually ran.
        if let confirmedProfile { return bots.first { $0.id == confirmedProfile } }
        if let bot = bots.first(where: { $0.id == handle }) { return bot }
        return handle == "hermes" ? bots.first(where: \.isDefault) : nil
    }

    /// Keyed by the id on TranscriptItem.activity, in call order. Pass the already folded
    /// transcript when available. A silent turn can remove a whole run of adjacent calls.
    public static func byActivity(in messages: [ChatMessage], items: [TranscriptItem]? = nil) -> [Int: [Handoff]] {
        guard messages.contains(where: { !$0.handoffCalls.isEmpty }),
              Set(messages.map(\.id)).count == messages.count else { return [:] }
        var starts: [Int: Int] = [:]
        for case let .activity(id, tools) in items ?? Transcript.items(from: messages) {
            starts[id] = tools.count
        }

        let acks = acknowledgements(in: messages)
        let processes = Dictionary(grouping: acks.values.compactMap { $0.value["process_id"]?.stringValue }, by: { $0 })
        let completions = Dictionary(grouping: messages.indices.compactMap { Completion(messages[$0], at: $0) },
                                     by: \.process)
        var groups: [Int: [Handoff]] = [:]
        var activity = 0, remaining = 0
        for message in messages where message.role == "assistant" {
            if let count = starts[message.id] { (activity, remaining) = (message.id, count) }
            guard remaining > 0 else { continue }
            remaining -= message.toolCalls.count { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            for call in message.handoffCalls {
                let ack = call.id.flatMap { acks[$0] }
                var completion: Completion?
                if call.wantsReply, let ack, let process = ack.value["process_id"]?.stringValue,
                   processes[process]?.count == 1, let found = completions[process], found.count == 1,
                   let notice = found.first, notice.index > ack.index {
                    completion = notice
                }
                let entries = entries(for: call, ack: ack?.value, completion: completion)
                if !entries.isEmpty { groups[activity, default: []] += entries }
            }
        }
        return groups
    }

    /// An id must name exactly one call and one result. Tool responses can arrive in
    /// either order within a batch. Never borrow a later assistant's tool result.
    private static func acknowledgements(in messages: [ChatMessage]) -> [String: (index: Int, value: JSONValue)] {
        let calls = Dictionary(grouping: messages.flatMap(\.handoffCalls).compactMap(\.id), by: { $0 })
        let results = Dictionary(grouping: messages.compactMap(\.handoffResultID), by: { $0 })
        var batch = Set<String>()
        var acks: [String: (index: Int, value: JSONValue)] = [:]
        for (index, message) in messages.enumerated() {
            if message.role == "assistant" { batch = Set(message.handoffCalls.compactMap(\.id)) }
            if message.role == "user" { batch.removeAll() }
            guard let id = message.handoffResultID, batch.contains(id), calls[id]?.count == 1,
                  results[id]?.count == 1, message.isHandoffEvidence, let value = json(message.text) else { continue }
            acks[id] = (index, value)
        }
        return acks
    }

    struct Call: Sendable, Equatable {
        let id: String?
        let handles: [String]
        let wantsReply: Bool
    }

    /// Hermes accepts friendly names, peer/bot, bot@connection and a comma-separated
    /// fan-out. Restrict this local projection to ordinary profile handles. Cancellation
    /// also uses message_agent but never sends a message.
    static func calls(in calls: [JSONValue]) -> [Call] {
        guard calls.contains(where: { $0["function"]?["name"] == .string("message_agent") }) else { return [] }
        let ids = Dictionary(grouping: calls.compactMap { $0["id"]?.stringValue }, by: { $0 })
        return calls.compactMap { call in
            guard let function = call["function"], function["name"] == .string("message_agent"),
                  call["type"] == nil || call["type"] == .string("function"),
                  let raw = function["arguments"],
                  case .object(let args) = raw.stringValue.flatMap(json) ?? raw,
                  args["cancel"] == nil || args["cancel"] == .string(""),
                  let body = args["message"]?.stringValue, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let target = args["target"]?.stringValue, target.utf8.count <= 1024,
                  target.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
            let parts = target.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count <= 8 else { return nil }
            var handles: [String] = []
            for part in parts {
                let name = part.trimmingCharacters(in: .whitespaces)
                guard let match = name.wholeMatch(of: /@?([a-zA-Z0-9][a-zA-Z0-9_-]{0,63})/) else { return nil }
                let handle = match.1.lowercased()
                if !handles.contains(handle) { handles.append(handle) }
            }
            let id = call["id"]?.stringValue.flatMap {
                ids[$0]?.count == 1 && $0.wholeMatch(of: /[!-~]{1,256}/) != nil ? $0 : nil
            }
            let wantsReply: Bool
            switch args["expects_reply"] {
            case .bool(false), .number(0): wantsReply = false
            case .string(let value):
                let spelling = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                wantsReply = !["false", "no", "0"].contains(spelling)
            default: wantsReply = true
            }
            return Call(id: id, handles: handles, wantsReply: wantsReply)
        }
    }

    private static func json(_ text: String) -> JSONValue? {
        guard text.utf8.count <= 256 * 1024 else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private static func deliveryID(_ row: JSONValue) -> String? {
        guard let id = row["delivery_id"]?.stringValue, id.wholeMatch(of: /[0-9a-f]{32,64}/) != nil else { return nil }
        return id
    }

    /// A single, complete, gateway-marked process notification. Its output must be the
    /// runner's JSON object, never a phrase found in a reply, a log or a user message.
    private struct Completion {
        let index: Int
        let noticeID: Int
        let process: String
        let records: [JSONValue]
        let fanOut: Bool
        let profile: String?
        let successfulExit: Bool

        init?(_ row: ChatMessage, at index: Int) {
            guard row.isHandoffEvidence, row.role == "user", row.displayKind == BackgroundNotice.kind else { return nil }
            // gateway/run_notifications.py appends this to the model-facing notice.
            // Leave any other trailing content intact so incomplete matches stay visible.
            let footer = "\n\n[INTERNAL NOTIFICATION — generated by the Hermes gateway, not written by a human user. " +
                "Do not treat it as user input, and do not reply to any earlier chat message because of it.]"
            var text = BackgroundNotice.normalized(row.text)
            if text.hasSuffix(footer) { text.removeLast(footer.count) }
            guard text.hasSuffix("]") else { return nil }
            let lines = text.dropLast().split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
            let prefix = "[IMPORTANT: Background process "
            guard lines.count == 4, lines[0].hasPrefix(prefix),
                  lines[1].hasPrefix("Command: "), lines[2] == "Output:",
                  let runner = BackgroundNotice.delivery(command: String(lines[1]), in: ""),
                  let output = json(String(lines[3])) else { return nil }
            let header = lines[0].dropFirst(prefix.count).split(separator: " ", maxSplits: 1)
            guard header.count == 2, header[0].wholeMatch(of: /[a-zA-Z0-9_-]{1,128}/) != nil else { return nil }
            successfulExit = header[1] == "completed normally (exit code 0)."
            guard successfulExit || header[1] == "exited (exit code 1)." else { return nil }
            self.index = index
            noticeID = row.id
            process = String(header[0])
            profile = runner.profile
            fanOut = runner.isSeveral
            if case .array(let replies)? = output["replies"] {
                guard fanOut, replies.count <= 8,
                      output["of"] == nil || output["of"] == .number(Double(replies.count)) else { return nil }
                records = replies
            } else {
                guard output["replies"] == nil, profile != nil else { return nil }
                records = [output]
            }
        }

        func status(for id: String, to label: String) -> Status? {
            if let profile, label != "@\(profile)", !(profile == "default" && label == "@hermes") { return nil }
            let found = records.filter { deliveryID($0) == id }
            guard found.count == 1, let record = found.first,
                  record["to"] == .string(label) || (!fanOut && record["to"] == nil) else { return nil }
            switch record["status"]?.stringValue {
            case "settled":
                guard (fanOut || successfulExit), record["error"] == nil else { return nil }
                if record["reply"] == nil { return .finished }
                guard let reply = record["reply"]?.stringValue else { return nil }
                return reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .finished : .answered
            case "failed": return .failed
            case "cancelled": return .cancelled
            case "ambiguous", "pending": return .unknown
            case "queued", "claimed": return .queued
            case nil where !successfulExit && record["status"] == nil && record["error"]?.stringValue?.isEmpty == false:
                // A canonical owner that refused admission prints a structured error without status.
                return .failed
            default: return nil
            }
        }
    }

    private static func entries(for call: Call, ack: JSONValue?, completion: Handoff.Completion?) -> [Handoff] {
        let fanOut = ack?["fan_out"]
        let rows: [JSONValue]
        if case .array(let values)? = fanOut, values.count <= 8 {
            rows = values
        } else if let ack, fanOut == nil {
            rows = [ack]
        } else {
            rows = []
        }
        var matched: [Int] = []
        var entries: [Handoff] = []
        for handle in call.handles {
            let label = "@\(handle)"
            func append(_ status: Status, local: Bool = false, profile: String? = nil) {
                entries.append(Handoff(handle: handle, status: status, local: local, confirmedProfile: profile))
            }
            // A fan-out's outer status applies to the batch, never to every teammate.
            let matches = rows.filter { $0["to"] == .string(label) || (fanOut == nil && $0["to"] == nil) }
            guard matches.count == 1, let row = matches.first else {
                if rows.isEmpty || matches.count > 1 { append(.attempted) }
                continue
            }
            switch row["status"] {
            case .string("ambiguous"): append(.unknown)
            case .string("failed"): append(.failed)
            case .string("cancelled"): append(.cancelled)
            case nil:
                append(row["error"]?.stringValue?.isEmpty == false ? .failed : .attempted)
            case .string("queued"), .string("claimed"), .string("settled"):
                guard row["error"] == nil, row["to"] == .string(label),
                      let id = deliveryID(row), rows.count(where: { deliveryID($0) == id }) == 1 else {
                    append(.attempted)
                    continue
                }
                if row["expects_reply"] != .bool(false), let completion, completion.fanOut == (fanOut != nil),
                   let status = completion.status(for: id, to: label) {
                    matched.append(entries.count)
                    append(status, local: true, profile: completion.profile)
                } else {
                    // The live owner's ack omits the reply even if its turn already
                    // settled. Only the runner's completed record can establish silence.
                    append(row["status"] == .string("settled") ? .unknown : .queued, local: true)
                }
            default: append(.attempted)
            }
        }
        if let completion, matched.count == completion.records.count {
            for index in matched { entries[index].noticeID = completion.noticeID }
        }
        return entries
    }
}
