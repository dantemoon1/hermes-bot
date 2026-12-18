import Foundation
import HermesKit
import Observation

/// A bot profile alone isn't enough to identify the chat, especially across sign-in or compaction.
struct GoalTarget: Equatable {
    let profile: String
    let root: String
    let stored: String
    let load: Int

    @MainActor init?(_ bot: Bot, _ roster: RosterModel) {
        guard let chat = bot.chat, !chat.liveID.isEmpty else { return nil }
        profile = bot.name
        root = chat.id
        stored = chat.liveID
        load = roster.loadCount
    }

    @MainActor func matches(_ chat: ChatModel, _ roster: RosterModel) -> Bool {
        !Task.isCancelled && !chat.isAbandoned && roster.chats[profile] === chat &&
        !roster.deleting.contains(profile) && roster.loadCount == load &&
        roster.bots.contains { $0.name == profile && $0.chat?.id == root && $0.chat?.liveID == stored }
    }
}

/// A dispatch may have succeeded before delivery starts. Never reopen on a new connection,
/// redirect this prompt into another goal, or put it back in the person's composer.
@MainActor struct GoalDelivery {
    let target: GoalTarget
    let connection: GatewayClient
    let session: String
    let saved: GoalSnapshot
    let resuming: Bool

    func matches(_ chat: ChatModel, _ roster: RosterModel, _ client: GatewayClient) -> Bool {
        target.matches(chat, roster) && client === connection && client === roster.webClient &&
        chat.liveStoredID == target.stored &&
        chat.liveChat(on: client)?.sessionID == session && !chat.questions.isWaiting
    }

    func verify(_ chat: ChatModel, _ roster: RosterModel, _ client: GatewayClient, _ open: LiveChat) async throws {
        guard open.sessionID == session, matches(chat, roster, client),
              let current = try? await client.goal(in: session, profile: target.profile),
              current.permitsDelivery(of: saved),
              matches(chat, roster, client) else { throw CancellationError() }
    }
}

@MainActor @Observable
public final class ChatGoals {
    private var target: GoalTarget?
    private var snapshot: GoalSnapshot?
    private var reads = 0
    public private(set) var changing = false
    private var changeProblem: String?
    private var readFailed = false
    public var problem: String? {
        changeProblem ?? (readFailed && snapshot != nil ? "Couldn’t check the goal." : nil)
    }
    public private(set) var canControl = true
    @ObservationIgnored private weak var lastReader: GatewayClient?

    public func current(_ bot: Bot, in roster: RosterModel) -> GoalSnapshot? {
        if let client = roster.webClient, client === roster.goalsUnsupportedOn { return nil }
        guard let target, target == GoalTarget(bot, roster), let chat = roster.chats[bot.id],
              chat.goals === self, target.matches(chat, roster) else { return nil }
        return snapshot
    }

    public func canCreate(in roster: RosterModel) -> Bool {
        guard let target, let bot = roster.bots.first(where: { $0.id == target.profile }),
              let current = current(bot, in: roster), current.goal == nil else { return false }
        return roster.offeredCommands.contains("goal")
    }

    /// Never create or resume a session to see if it has a goal. An authority may know
    /// the stored id already. Legacy connections need an open handle from an earlier turn.
    public func read(_ bot: Bot, in roster: RosterModel) async {
        guard !changing, let key = GoalTarget(bot, roster), let chat = roster.chats[bot.id],
              key.matches(chat, roster), chat.goals === self else { return }
        reads += 1
        let ticket = reads
        if target != key {
            target = key
            snapshot = nil
            changeProblem = nil
            canControl = true
            readFailed = false
        }
        guard let client = roster.webClient else { return }
        guard client !== roster.goalsUnsupportedOn else { snapshot = nil; return }
        if lastReader !== client {
            lastReader = client
            if !canControl { canControl = true; changeProblem = nil }
        }
        do {
            let live = chat.liveChat(on: client)
            let id = chat.liveStoredID == key.stored ? live?.sessionID : nil
            let result = try await client.goal(in: id ?? key.stored, profile: key.profile)
            guard ticket == reads, client === roster.webClient, key.matches(chat, roster) else { return }
            snapshot = result
            readFailed = false
        } catch {
            guard ticket == reads, client === roster.webClient, key.matches(chat, roster) else { return }
            if case GatewayError.unsupported(method: "session.control.read") = error {
                roster.goalsUnsupportedOn = client
                snapshot = nil
            } else {
                // Keep the last known value. Every action independently verifies it.
                readFailed = true
            }
        }
    }

    public func follow(_ bot: Bot, in roster: RosterModel) async {
        guard let key = GoalTarget(bot, roster), let chat = roster.chats[bot.id], key.matches(chat, roster),
              let client = roster.webClient, client !== roster.goalsUnsupportedOn else { return }
        let events = await client.events()
        await read(bot, in: roster)
        guard client !== roster.goalsUnsupportedOn else { return }
        for await event in events where event.type == "session.control.update" {
            guard client === roster.webClient, key.matches(chat, roster) else { return }
            if let id = event.sessionID, id == key.stored || id == chat.liveChat(on: client)?.sessionID {
                await read(bot, in: roster)
            }
        }
    }

    public enum Change: Equatable, Sendable {
        case start(String), control(GoalAction)
    }

    /// Newlines introduce Hermes's contract fields. This input is a single objective.
    /// The explicit -- keeps "pause", "gate add", etc. in the person's words.
    public static func objective(_ words: String) -> String {
        words.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    public func change(_ change: Change, from shown: GoalSnapshot, for bot: Bot, in roster: RosterModel) async -> Bool {
        guard !changing else { return false }
        guard let key = target, let chat = roster.chats[bot.id], chat.goals === self,
              current(bot, in: roster) == shown else {
            changeProblem = "The goal changed. Check it again."
            await read(bot, in: roster)
            return false
        }
        changing = true
        reads += 1
        changeProblem = nil
        defer { changing = false }
        let visit = chat.leaves
        let needsTurn = change != .control(.pause) && change != .control(.clear)
        func ready() -> Bool {
            chat.leaves == visit && key.matches(chat, roster) && chat.commandOpen == nil && (!needsTurn ||
                (chat.phase == .loaded && !chat.isWorking && !chat.cannotSend && !chat.approvalsHeld &&
                 !chat.questions.isWaiting && chat.confirming == nil))
        }
        guard ready() else { changeProblem = "Wait for this turn to finish."; return false }

        do {
            let client = try await roster.liveClient()
            guard ready(), client === roster.webClient, chat.liveChat(on: client) == nil || chat.liveStoredID == key.stored else {
                throw CancellationError()
            }
            // Only an explicit change that may send a turn needs to open an existing chat.
            // Share the command-opening lock with other commands and ordinary sends.
            if needsTurn && chat.liveChat(on: client) == nil {
                let opening = Task {
                    guard client === roster.webClient, key.matches(chat, roster), chat.leaves == visit else { throw CancellationError() }
                    return (client, try await chat.liveChat(of: bot, on: client, through: roster))
                }
                chat.commandOpen = opening
                defer { if chat.commandOpen == opening { chat.commandOpen = nil } }
                _ = try await opening.value
            }
            let live = chat.liveChat(on: client)
            let session = live?.sessionID ?? key.stored
            func stillHere() -> Bool {
                ready() && client === roster.webClient && chat.liveChat(on: client)?.sessionID == live?.sessionID &&
                (live == nil || chat.liveStoredID == key.stored)
            }
            guard stillHere() else { throw CancellationError() }
            let before = try await client.goal(in: session, profile: key.profile)
            guard stillHere() else { throw CancellationError() }
            readFailed = false
            snapshot = before
            guard before == shown else {
                changeProblem = "The goal changed. Check it again."
                return false
            }
            let after: GoalSnapshot
            let prompt: String?
            switch change {
            case .start(let words):
                let title = Self.objective(words)
                guard before.goal == nil, canCreate(in: roster), !title.isEmpty, let live else { return false }
                let outcome = try await client.runCommand("/goal -- \(title)", in: live, profile: key.profile)
                after = try await client.goal(in: session, profile: key.profile)
                guard after.goal?.status == .active, after.goal?.title == title else { throw CancellationError() }
                // An exec-only acknowledgement does not authorize a synthetic kickoff.
                if case .send(let text, _) = outcome { prompt = text } else { prompt = nil }
            case .control(let action):
                guard canControl, let goal = before.goal, goal.status != .unknown else { return false }
                switch action {
                case .pause: guard [.active, .waiting].contains(goal.status) else { return false }
                case .resume: guard goal.status == .paused else { return false }
                case .clear: break
                }
                (after, prompt) = try await client.changeGoal(action, in: session, profile: key.profile)
                if action == .clear {
                    guard after.goal == nil else { throw CancellationError() }
                } else {
                    guard after.goal?.created == goal.created, after.goal?.title == goal.title,
                          after.goal?.status == (action == .pause ? .paused : .active) else { throw CancellationError() }
                }
            }
            guard stillHere() else { throw CancellationError() }
            snapshot = after
            switch change {
            case .start:
                Telemetry.shared.record(.goalEdited(action: .created))
            case .control(.clear):
                Telemetry.shared.record(.goalEdited(action: .deleted))
            case .control(.pause), .control(.resume):
                Telemetry.shared.record(.goalEdited(action: .statusChanged))
            }
            if needsTurn {
                let delivery = GoalDelivery(target: key, connection: client, session: session, saved: after,
                                            resuming: change == .control(.resume))
                guard let prompt, chat.sendGoalTurn(prompt, for: bot, through: roster, delivery: delivery) else {
                    changeProblem = "The goal is saved. The next message didn’t go through."
                    return false
                }
            }
            return true
        } catch {
            guard key.matches(chat, roster) else { return false }
            if case GatewayError.unsupported(method: "session.control") = error {
                canControl = false
                changeProblem = "This gateway only supports viewing goals."
            } else {
                changeProblem = "Couldn’t confirm the change. Check the goal before trying again."
            }
            if let client = roster.webClient {
                let id = chat.liveStoredID == key.stored ? chat.liveChat(on: client)?.sessionID : nil
                let refreshed = try? await client.goal(in: id ?? key.stored, profile: key.profile)
                guard key.matches(chat, roster), client === roster.webClient else { return false }
                if let refreshed { snapshot = refreshed }
                readFailed = refreshed == nil
            }
            return false
        }
    }
}
