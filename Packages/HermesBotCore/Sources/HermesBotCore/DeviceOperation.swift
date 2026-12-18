import Foundation
import HermesKit
import Observation

/// Created only by the active composer. A server can consume a result for
/// this turn, but cannot supply an action, query, title or list.
@MainActor @Observable
public final class DeviceOperation {
    public enum State: Equatable {
        case ask, running, closed, denied, off, removed, undoFailed
        case result(DeviceOutcome)
    }

    public let id = UUID().uuidString
    public let action: DeviceAction
    public let words: String
    public let sources: DeviceConnections
    public private(set) var state: State = .ask
    public private(set) var busy = false
    public var source: DeviceConnections.Source { action.source }
    private weak var chat: ChatModel?
    private weak var roster: RosterModel?
    private let bot: Bot
    private let visit: Int
    private let generation: Int
    private let expires = ContinuousClock.now + .seconds(120)
    private let note: Int
    private var revision: Int
    private let client: ObjectIdentifier?
    private var taken = false
    public private(set) var submitted = false

    init(_ action: DeviceAction, words: String, bot: Bot, chat: ChatModel, roster: RosterModel,
         sources: DeviceConnections, note: Int) {
        self.action = action
        self.words = words
        self.bot = bot
        self.chat = chat
        self.roster = roster
        self.sources = sources
        self.note = note
        visit = chat.leaves
        generation = sources.generation
        revision = sources.revision(action.source)
        client = roster.connectionID
    }

    private var current: Bool {
        guard let chat, let roster, !Task.isCancelled, roster.deviceConnections === sources,
              sources.live, sources.active, sources.generation == generation, chat.leaves == visit,
              client == roster.connectionID, roster.phase == .loaded, roster.connectionIssue == nil,
              chat.belongs(to: ChatTarget(bot), in: roster), ContinuousClock.now < expires,
              let now = roster.bots.first(where: { $0.id == bot.id }) else { return false }
        return now.chat?.liveID == bot.chat?.liveID && now.provider == bot.provider && now.model == bot.model
    }

    private var authorized: Bool {
        guard current, let store = sources.store, sources.access(source) == .connected,
              sources.revision(source) == revision, state == .running else { return false }
        let permission = store.permission(source)
        return permission == (sources.limited(source) ? .limited : .allowed)
    }

    func start() {
        switch sources.access(source) {
        case .available: break
        case .off: settle(.off)
        case .denied, .unavailable: settle(.denied)
        case .connected: run()
        }
    }

    public func allow() async {
        guard state == .ask, !busy else { return }
        guard current else { cancel(); return }
        busy = true
        await sources.connect(source) { [weak self] in self?.current == true && self?.state == .ask }
        busy = false
        guard current, state == .ask else { cancel(); return }
        revision = sources.revision(source)
        if sources.access(source) == .connected { run() }
        else { settle(.denied) }
    }

    public func cancel() {
        if state == .ask || state == .running { settle(.closed) }
    }

    private func settle(_ result: State) {
        state = result
        guard let chat else { return }
        if chat.pendingDevice === self { chat.pendingDevice = nil }
        chat.finish(note, "")
    }

    private func run() {
        guard state == .ask, let store = sources.store else { return }
        state = .running
        Task { [self] in
            guard authorized else { cancel(); return }
            let writing = !action.isRead
            if writing, !sources.reserve(id) { settle(.result(.unchanged)); return }
            let result = await store.perform(action) { [weak self] in self?.authorized == true }
            if writing {
                if case .added(_, let token) = result {
                    sources.writes[id]?.token = token
                    _ = sources.persist()
                }
                if sources.live { settle(.result(result)) }
                return
            }
            guard authorized else { cancel(); return }
            if case .answer(let answer) = result, await passToBot(answer) { return }
            if authorized { settle(.result(result)) } else { cancel() }
        }
    }

    /// Local is always a complete fallback. An opt-in server must still
    /// declare the exact same route for the actual bot before each read.
    private func passToBot(_ text: String) async -> Bool {
        let answer = source == .contacts ? text : "\(TimeZone.current.identifier)\n\(text)"
        guard let policy = sources.policy, policy["provider"]?.stringValue == bot.provider,
              let roster, let client = roster.webClient, let chat, !chat.isWorking, bot.chat != nil,
              !answer.isEmpty, answer.utf8.count <= 4096,
              let response = try? await client.request("plugin.hermie-device.describe", .object(["profile": .string(bot.id)]),
                                                       timeout: .seconds(3)),
              response == policy, let identity = await client.deviceIdentity(),
              identity.key == sources.file?.lastPathComponent, authorized, !chat.isWorking else { return false }
        let expectedSend = chat.sendCount + 1
        let read = DeviceRead(policy: policy) { [weak self, weak chat] in
            guard let self, authorized, !taken, submitted, let chat, chat.sendCount == expectedSend, chat.canAnswerDeviceRead else { return nil }
            taken = true
            return answer
        }
        guard chat.submitDevice(words, read: read, to: bot, through: roster) else { return false }
        submitted = true
        chat.pendingDevice = nil
        await chat.settled()
        await client.expireDeviceRead(read.id)
        if taken || !authorized {
            chat.dismissNote(note)
        } else { settle(.result(.answer(text))) }
        return true
    }

    public func undo() async {
        guard case .result(.added(_, let token)) = state, !busy, let store = sources.store,
              let chat, let roster, chat.belongs(to: ChatTarget(bot), in: roster) else { return }
        let revision = sources.revision(.reminders), visit = chat.leaves, generation = sources.generation
        busy = true
        let removed = await store.undo(token) { [self] in
            sources.active && sources.live && sources.generation == generation && chat.leaves == visit &&
            sources.revision(.reminders) == revision && sources.access(.reminders) == .connected &&
            sources.writes[id]?.token == token && sources.writes[id]?.removed == false &&
            roster.deviceConnections === sources && chat.belongs(to: ChatTarget(bot), in: roster)
        }
        busy = false
        if removed {
            sources.writes[id]?.removed = true
            _ = sources.persist()
        }
        state = removed ? .removed : .undoFailed
    }
}

extension ChatModel {
    /// Only the iOS keyboard's submit action uses this entry point.
    public func submitFromDevice(to target: ChatTarget, through roster: RosterModel) {
        guard pendingDevice == nil, !checkingDevice else { return }
        guard let bot = target.bot, let sources = roster.deviceConnections, !sources.isSample,
              shareReview == nil, attachments.isEmpty, filesBeingRead == 0, draftReference(for: target) == nil,
              !draft.isEmpty, !draft.hasPrefix("/") else {
            submit(to: target, through: roster)
            return
        }
        let words = draft
        // When native `hermie_phone` tool is active and supported by the connected gateway,
        // send ordinary sentences straight to the bot (keeping only local AlarmKit clock actions).
        if sources.phoneToolEnabled {
            if let companion = sources.companion, companion.handles(words) {
                guard !isWorking, canUseDevice(target, roster, sources),
                      let card = companion.begin(words, guide: false, coffeeAdvice: coffeeAdvice(for: bot, through: roster, sources: sources))
                else { return }
                activeCompanion = companion
                draft = ""
                let note = addNote(.line, asked: words)
                companionNotes[note] = card
                finish(note, "")
                return
            }
            submit(to: target, through: roster)
            return
        }
        let direct = DeviceAction.requested(by: words)
        guard !isWorking else {
            if direct == nil && sources.companion?.handles(words) != true { submit(to: target, through: roster) }
            return
        }
        guard canUseDevice(target, roster, sources) else { return }
        sources.refreshPermissions()
        let guide = DeviceGuide.requested(words)
        if let companion = sources.companion, !(guide && sources.policy != nil) {
            if let card = companion.begin(words, guide: guide, coffeeAdvice: coffeeAdvice(for: bot, through: roster, sources: sources)) {
                activeCompanion = companion
                draft = ""
                let note = addNote(.line, asked: words)
                companionNotes[note] = card
                finish(note, "")
                return
            }
        }
        if let direct { perform(direct, bot, roster, sources) }
        else { submit(to: target, through: roster) }
    }

    func canUseDevice(_ target: ChatTarget, _ roster: RosterModel, _ sources: DeviceConnections) -> Bool {
        belongs(to: target, in: roster) && phase == .loaded && !cannotSend && !approvalsHeld &&
        !questions.isWaiting && !isAbandoned && commandOpen == nil && confirming == nil && sources.active && sources.live
    }

    private func perform(_ action: DeviceAction, _ bot: Bot, _ roster: RosterModel, _ sources: DeviceConnections) {
        let words = draft
        draft = ""
        let note = addNote(.line, asked: words)
        let operation = DeviceOperation(action, words: words, bot: bot, chat: self, roster: roster, sources: sources, note: note)
        pendingDevice = operation
        deviceNotes[note] = operation
        operation.start()
    }
}
