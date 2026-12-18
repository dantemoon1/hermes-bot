import Foundation
import HermesBotUI
import HermesKit

/// A conversation's current run. A question pauses it, even when the phone that
/// opened the chat didn't send the message. Never put message content in this value.
public struct ConversationWork: Equatable, Sendable {
    public let target: PushTarget
    public let began: Date
    public let needsAnswer: Bool

    public init(target: PushTarget, began: Date, needsAnswer: Bool) {
        self.target = target
        self.began = began
        self.needsAnswer = needsAnswer
    }
}

extension RosterModel {
    /// Only conversations already in memory. Looking at progress must never open a chat
    /// or start an agent. Keep the order steady when a refresh reorders the roster.
    public var conversationWork: [ConversationWork] {
        var runs: [ConversationWork] = []
        for key in chats.keys.sorted() {
            guard let chat = chats[key], key != ChatTarget.draftKey,
                  let since = chat.workBegan else { continue }
            let target: PushTarget
            if let id = ChatTarget.regularSessionID(fromKey: key) {
                target = .chat(id, root: regularState.chats.first(where: { $0.id == id })?.lineageRootID)
            } else {
                target = .bot(key)
            }
            runs.append(.init(target: target, began: since, needsAnswer: chat.questions.isWaiting))
        }
        for id in groupState.rooms.keys.sorted() {
            guard let room = groupState.rooms[id], let since = room.workBegan, !room.isStopping else { continue }
            runs.append(.init(target: .group(id), began: since, needsAnswer: !room.status.approvals.isEmpty))
        }
        return runs
    }

    /// One indicator per room. A bot waiting for its turn isn't working yet.
    public func teamProgress(in group: GroupChat, room: GroupRoom) -> WorkProgress? {
        let status = room.status
        guard let began = room.workBegan, status.approvals.isEmpty else { return nil }
        let active = status.work.filter { $0.status != "queued" }
        let names = active.map { name(ofMember: $0.memberID, in: group) }
        let queued = status.work.filter { $0.status == "queued" }.map { name(ofMember: $0.memberID, in: group) }
        let steps = active.enumerated().map { index, work in
            let tool = work.tool.flatMap { $0.isEmpty ? nil : WorkStep(tool: ShownText.visible($0, oneLine: true)) }
            return WorkStep(member: names[index], title: work.status == "stopping" ? "Stopping" : tool?.title ?? "Working")
        } + queued.map { WorkStep(member: $0, title: "Up next", queued: true) }
        return WorkProgress(began: began, stopping: room.isStopping || (!active.isEmpty && active.allSatisfy { $0.status == "stopping" }),
                            team: names.isEmpty ? (queued.first.map { $0 + " is up next" } ?? "Working") : names.formatted(.list(type: .and)),
                            queued: names.isEmpty && !queued.isEmpty, steps: steps)
    }
}

extension RosterModel {
    /// A cold launch has no sending task. Verify an existing activity without
    /// opening a session. A network error cannot prove the job finished.
    public enum WorkCheck { case running, waiting, ended, unknown }

    static func workCheck(_ rows: [ChatAtWork], matching ids: Set<String>) -> WorkCheck {
        // Another device can have an idle handle for the same stored conversation.
        let live = rows.filter { $0.mayBeAsking && (ids.contains($0.id) || ids.contains($0.storedID)) }
        if live.contains(where: { $0.status == "waiting" }) { return .waiting }
        return live.isEmpty ? .ended : .running
    }

    /// A local answer or stop can retire the activity immediately. Losing a stream
    /// is ambiguous, so leave that case for a read from the gateway.
    public func workEnded(_ target: PushTarget) -> Bool {
        let key: String
        switch target {
        case .group(let id):
            guard let room = groupState.rooms[id] else { return false }
            return room.isStopping || (room.phase == .loaded && room.workBegan == nil)
        case .bot(let id): key = id
        case .chat(let id, _): key = ChatTarget.regularKey(id)
        }
        guard let work = chats[key]?.work else { return false }
        return work.stage == .done || work.stage == .stopping
    }

    public func checkWork(_ target: PushTarget) async -> WorkCheck {
        guard phase == .loaded, let client = webClient else { return .unknown }
        do {
            let ids: Set<String>
            let profile: String
            switch target {
            case .group(let id):
                let status = try await client.groupState(id).status
                if !status.approvals.isEmpty { return .waiting }
                return status.isWorking || !status.work.isEmpty ? .running : .ended
            case .bot(let id):
                guard let chat = bots.first(where: { $0.id == id })?.chat else { return .unknown }
                profile = id
                ids = [chat.id, chat.liveID]
            case .chat(let id, let root):
                let current = regularChats.first { target.isChat($0.id, root: $0.lineageRootID) }
                profile = current?.profile ?? "default"
                ids = Set([id, root, current?.id].compactMap { $0 })
            }
            let authority = await client.sessionAuthorityOnceGreeted()
            let rows = try await client.chatsAtWork(profile: authority ? profile : nil)
            return Self.workCheck(rows, matching: ids)
        } catch {
            return .unknown
        }
    }
}
