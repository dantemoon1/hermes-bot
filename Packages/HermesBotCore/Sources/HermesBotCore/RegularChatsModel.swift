import Foundation
import HermesKit
import Observation

/// Lifecycle state for loading regular chats on the gateway's `default` profile.
public enum RegularChatsPhase: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case unsupported
    case failed(String)
}

/// How saving a per-session model choice finished.
public enum RegularModelSaving: Equatable, Sendable {
    case saved
    case needsConfirming(String, token: String?)
    case failed(String)
}

/// Backing observable store for regular Chats mode, owned by `RosterModel`.
@Observable
@MainActor
public final class RegularChatsState {
    struct BoolGuard {
        let value: Bool
        let until: Date
        let number: Int
    }

    struct StringGuard {
        let value: String
        let until: Date
        let number: Int
    }

    var appMode: AppMode
    @ObservationIgnored let modeDefaults: UserDefaults?

    var chats: [RegularChat] = []
    var phase: RegularChatsPhase = .idle
    var selection: ChatSelection? = nil

    @ObservationIgnored var history = BotHistory()
    @ObservationIgnored var isGoingThroughHistory = false

    public var draftModel: ModelChoice? = nil
    public var draftReasoning: ReasoningLevel? = nil

    public var cannotPickModel = false
    public var cannotSetReasoning = false
    /// The model last saved on each chat from here, with its provider: two providers may
    /// offer one model, and an older gateway's list does not say which serves a chat.
    public var modelSaved: [String: ModelChoice] = [:]
    /// Chats the person marked unread while they were showing: not counted as read by being
    /// on screen, until turned to again or the app comes back to the front.
    var keptUnread: Set<String> = []
    public var cannotMutate = false
    public var cannotBranch = false

    public var deletingIDs: Set<String> = []
    @ObservationIgnored var deletedIDs: Set<String> = []
    var previews: [String: String] = [:]
    /// How far each chat's history has been put on screen, by the chat's last-active time
    /// as it was when its messages were last read in.
    @ObservationIgnored var shownThrough: [String: Date] = [:]
    /// Chats opened from search that the sidebar's own reading does not list (older than it
    /// reaches): kept in the list while the app runs, so they stay open.
    @ObservationIgnored var openedFromSearch: [String: RegularChat] = [:]
    /// One key per draft's creation, sent again if the first try's answer was lost, so the
    /// gateway does not make a second chat.
    /// The making of the draft's chat as first asked: its key with the model and level sent,
    /// kept until the gateway answers, so a try whose answer was lost is asked again exactly.
    @ObservationIgnored var draftCreation: (key: String, model: ModelChoice?, reasoning: ReasoningLevel?)?
    @ObservationIgnored var silentlyMarking: Set<String> = []
    /// Read marks the gateway refused with nothing new stored, by the newest row then shown.
    @ObservationIgnored var readRefusals: [String: (row: Int?, count: Int)] = [:]

    @ObservationIgnored var optimisticPending: [String: (chat: RegularChat, until: Date)] = [:]
    @ObservationIgnored var pinGuards: [String: BoolGuard] = [:]
    @ObservationIgnored var readGuards: [String: BoolGuard] = [:]
    @ObservationIgnored var titleGuards: [String: StringGuard] = [:]
    @ObservationIgnored var guardCounter = 0

    var searchResults: [ChatSearchResult] = []
    var isSearching = false
    @ObservationIgnored var searchGeneration = 0
    @ObservationIgnored var searchTask: Task<Void, Never>?

    @ObservationIgnored var settingsSaving: [String: Task<Void, Never>] = [:]
    var modelSavesMade: [String: Int] = [:]
    public var reasoningSaved: [String: ReasoningLevel] = [:]

    @ObservationIgnored var activeLoadCount = -1
    @ObservationIgnored weak var boundClient: GatewayClient?
    @ObservationIgnored weak var listedClient: GatewayClient?
    @ObservationIgnored var refreshReadingsBegun = 0
    @ObservationIgnored var refreshReadingShown = 0

    init(modeDefaults: UserDefaults? = nil) {
        self.modeDefaults = modeDefaults
        if let raw = modeDefaults?.string(forKey: AppMode.storageKey),
           let saved = AppMode(rawValue: raw) {
            self.appMode = saved
        } else {
            self.appMode = .bots
        }
    }

    func nextGuardNumber() -> Int {
        guardCounter += 1
        return guardCounter
    }

    func reset(bind client: GatewayClient? = nil, loadCount: Int = -1) {
        chats = []
        phase = .idle
        // Try Again reloads this gateway but keeps its ChatModels. Keep the New
        // Chat request with its draft as well, including the key for a creation
        // whose reply was lost. Leaving the gateway calls reset without a client.
        if client == nil {
            draftModel = nil
            draftReasoning = nil
            draftCreation = nil
            optimisticPending = [:]
            selection = nil
        } else if case .chat(let id) = selection, optimisticPending[id] == nil {
            selection = nil
        }
        history = BotHistory()
        isGoingThroughHistory = false
        cannotPickModel = false
        cannotSetReasoning = false
        modelSaved = [:]
        keptUnread = []
        cannotMutate = false
        cannotBranch = false
        deletingIDs = []
        deletedIDs = []
        previews = [:]
        shownThrough = [:]
        openedFromSearch = [:]
        silentlyMarking = []
        readRefusals = [:]
        pinGuards = [:]
        readGuards = [:]
        titleGuards = [:]
        searchResults = []
        isSearching = false
        searchGeneration += 1
        searchTask?.cancel()
        searchTask = nil
        settingsSaving = [:]
        modelSavesMade = [:]
        reasoningSaved = [:]
        refreshReadingsBegun = 0
        refreshReadingShown = 0
        boundClient = client
        listedClient = client
        activeLoadCount = loadCount
    }
}

extension RosterModel {
    // MARK: - Mode & Selection

    public var appMode: AppMode {
        get { regularState.appMode }
        set {
            guard regularState.appMode != newValue else { return }
            regularState.appMode = newValue
            regularState.modeDefaults?.set(newValue.rawValue, forKey: AppMode.storageKey)
            lookedAgainFromModeSwitch()
            if newValue == .chats {
                if regularState.selection == nil {
                    regularState.selection = regularOrder.first.map { .chat($0) } ?? .draft
                    catchUpRegularShowing()
                }
                if regularState.phase == .idle || regularState.phase == .loading {
                    Task { [weak self] in _ = await self?.refreshRegularChats() }
                }
            }
        }
    }

    public var regularChats: [RegularChat] { regularState.chats }
    public var regularChatsPhase: RegularChatsPhase { regularState.phase }
    public var regularChatSearchResults: [ChatSearchResult] { regularState.searchResults }
    public var isSearchingRegularChats: Bool { regularState.isSearching }

    public var chatSelection: ChatSelection? {
        get { regularState.selection }
        set {
            let old = regularState.selection
            regularState.selection = newValue
            // Turned to: a mark made while a chat was showing has been looked past.
            if old != newValue { regularState.keptUnread = [] }
            if let oldID = old?.sessionID,
               !regularState.isGoingThroughHistory,
               old != newValue {
                regularState.history.left(oldID)
            }
            if appMode == .chats, case .chat = newValue {
                if old != newValue { noteReadMark() }
                markSelectedRegularChatViewedIfNeeded()
            }
        }
    }

    public var selectedRegularChat: RegularChat? {
        guard case .chat(let id) = regularState.selection else { return nil }
        return regularState.chats.first { $0.id == id && !regularState.deletingIDs.contains($0.id) }
    }

    var activeRegularTarget: ChatTarget? {
        guard appMode == .chats else { return nil }
        if let selectedRegularChat { return ChatTarget(selectedRegularChat) }
        if regularState.selection == .draft { return .draft() }
        return nil
    }

    public var currentTarget: ChatTarget? {
        switch appMode {
        // A group chat showing is no bot's chat: nothing meant for one acts on the bot behind it.
        case .bots: groupState.selectedID == nil ? selected.map(ChatTarget.init) : nil
        case .chats: activeRegularTarget
        }
    }

    /// The regular chat a draft's model became once its first message made it: the chat
    /// whose model it now is. Nil while it is still a draft.
    public func regularChat(holding model: ChatModel) -> RegularChat? {
        guard chats[ChatTarget.draftKey] !== model else { return nil }
        return regularState.chats.first { chats[ChatTarget.regularKey($0.id)] === model }
    }

    public var regularOrder: [String] {
        regularSections.flatMap { $0.chats.map(\.id) }
    }

    public var regularSections: [ChatDateGroup.Section] {
        let visible = regularState.chats.filter { !regularState.deletingIDs.contains($0.id) && !regularState.deletedIDs.contains($0.id) }
        return ChatDateGroup.sections(
            for: visible,
            pinned: { self.isPinned($0) },
            needsAttention: { self.isWaiting(for: $0) }
        )
    }

    public var botsNeedAttention: Bool {
        bots.contains { !deleting.contains($0.id) && (showsDot(for: $0) || waitingText(for: $0) != nil) }
            || groupsNeedAttention
    }

    public var chatsNeedAttention: Bool {
        if let draftQuestions = chats[ChatTarget.draftKey]?.questions,
           draftQuestions.isWaiting,
           !(appMode == .chats && regularState.selection == .draft && isLookedAt) {
            return true
        }
        return regularState.chats.contains { chat in
            showsDot(for: chat)
        }
    }

    public func toggleAppMode() {
        appMode = appMode.other
    }

    public func startNewRegularChat() {
        appMode = .chats
        if chatSelection == .draft {
            chats[ChatTarget.draftKey]?.focus()
        } else {
            chatSelection = .draft
        }
    }

    public func selectRegularChat(_ id: String) {
        appMode = .chats
        chatSelection = .chat(id)
    }

    func goBackRegular() {
        guard let id = regularState.history.goBack(from: regularState.selection?.sessionID, among: Set(regularOrder)) else { return }
        regularState.isGoingThroughHistory = true
        chatSelection = .chat(id)
        regularState.isGoingThroughHistory = false
    }

    func goForwardRegular() {
        guard let id = regularState.history.goForward(from: regularState.selection?.sessionID, among: Set(regularOrder)) else { return }
        regularState.isGoingThroughHistory = true
        chatSelection = .chat(id)
        regularState.isGoingThroughHistory = false
    }

    public func goBackInCurrentMode() {
        switch appMode {
        case .bots: goBack()
        case .chats: goBackRegular()
        }
    }

    public func goForwardInCurrentMode() {
        switch appMode {
        case .bots: goForward()
        case .chats: goForwardRegular()
        }
    }

    var regularNeedsAttention: Set<String> {
        Set(regularState.chats.compactMap { chat in
            showsDot(for: chat) ? chat.id : nil
        })
    }

    public func canSelectUnreadInCurrentMode() -> Bool {
        switch appMode {
        case .bots:
            nextUnreadInBots() != nil
        case .chats:
            BotOrder.nextUnread(after: regularState.selection?.sessionID, in: regularOrder, unread: regularNeedsAttention) != nil
        }
    }

    /// The next bot or group chat with a dot after the one showing, going round: the bots in
    /// their order, then the groups in theirs.
    private func nextUnreadInBots() -> String? {
        let all = order + groups.map { Self.groupKey($0.id) }
        let dotted = needsAttention.union(groups.filter { showsDot(for: $0) }.map { Self.groupKey($0.id) })
        return BotOrder.nextUnread(after: showingGroup.map { Self.groupKey($0.id) } ?? selectedID, in: all, unread: dotted)
    }

    public func selectNextUnreadInCurrentMode() {
        switch appMode {
        case .bots:
            guard let id = nextUnreadInBots() else { return }
            if let groupID = Self.groupID(fromKey: id) {
                if let group = groups.first(where: { $0.id == groupID }) { show(group) }
            } else {
                selectedID = id
            }
        case .chats:
            if let id = BotOrder.nextUnread(after: regularState.selection?.sessionID, in: regularOrder, unread: regularNeedsAttention) {
                selectRegularChat(id)
            }
        }
    }

    // MARK: - Display & Guards

    public func isPinned(_ chat: RegularChat) -> Bool {
        if let guardState = regularState.pinGuards[chat.id], guardState.until > .now {
            return guardState.value
        }
        return chat.isPinned
    }

    public func isWaiting(for chat: RegularChat) -> Bool {
        !regularState.deletingIDs.contains(chat.id)
            && !regularState.deletedIDs.contains(chat.id)
            && chats[ChatTarget.regularKey(chat.id)]?.questions.isWaiting == true
    }

    public func showsDot(for chat: RegularChat) -> Bool {
        guard !regularState.deletingIDs.contains(chat.id), !regularState.deletedIDs.contains(chat.id) else {
            return false
        }
        let isUnread: Bool
        if let guardState = regularState.readGuards[chat.id], guardState.until > .now {
            isUnread = guardState.value
        } else {
            isUnread = chat.isUnread
        }
        let inFront = appMode == .chats && regularState.selection == .chat(chat.id) && isLookedAt
        // An answer arriving in the chat in front is being read as it comes: no dot for it,
        // though it is noted as read on the gateway only once it is on screen as stored.
        if isUnread { return !(inFront && chats[ChatTarget.regularKey(chat.id)]?.isWorking == true) }
        return isWaiting(for: chat) && !inFront
    }

    public static func hidesDuplicatePreview(title: String, preview: String) -> Bool {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPreview = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPreview.isEmpty else { return true }
        if trimmedPreview == trimmedTitle { return true }
        if trimmedTitle.hasSuffix("…") {
            let stem = String(trimmedTitle.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stem.isEmpty, trimmedPreview.hasPrefix(stem) { return true }
        }
        if trimmedPreview.hasSuffix("…") {
            let stem = String(trimmedPreview.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stem.isEmpty, trimmedTitle.hasPrefix(stem) { return true }
        }
        return false
    }

    public func rowTitle(for chat: RegularChat) -> String {
        if let guardState = regularState.titleGuards[chat.id], guardState.until > .now {
            let trimmed = guardState.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return chat.displayTitle
    }

    public func rowPreview(for chat: RegularChat) -> String {
        if let waiting = waitingText(for: ChatTarget(chat)) { return waiting }
        if let live = regularState.previews[chat.id], !live.isEmpty { return live }
        return chat.preview
    }

    // MARK: - Target-Agnostic Helpers

    public func isWorking(_ target: ChatTarget) -> Bool {
        chats[target.key]?.isWorking ?? false
    }

    public func waitingText(for target: ChatTarget) -> String? {
        switch target.kind {
        case .bot(let bot):
            return waitingText(for: bot)
        case .regular(let chat):
            guard !regularState.deletingIDs.contains(chat.id),
                  let first = chats[target.key]?.questions.open.first else { return nil }
            return Self.waitingText(for: first.question.kind)
        case .draft:
            guard let first = chats[target.key]?.questions.open.first else { return nil }
            return Self.waitingText(for: first.question.kind)
        }
    }

    func messages(for target: ChatTarget, limit: Int = GatewayClient.chatReadLimit) async throws -> [ChatMessage] {
        switch target.kind {
        case .bot(let bot):
            return try await messages(for: bot, limit: limit)
        case .regular(let chat):
            let client = try await liveClient()
            return try await client.chatMessages(sessionID: chat.id, profile: chat.profile, limit: limit)
        case .draft:
            return []
        }
    }

    func didShow(_ target: ChatTarget) {
        switch target.kind {
        case .bot(let bot):
            didShow(bot)
        case .regular(let chat):
            regularState.shownThrough[chat.id] = chat.lastActive ?? .distantPast
            if appMode == .chats, isLookedAt, regularState.selection == .chat(chat.id) {
                catchUpRegularShowing()
            }
        case .draft:
            break
        }
    }

    /// Brings the regular chat that is showing up to date when something was said in it that
    /// is not on screen (from another device), and counts as read what is.
    /// Still one of the chats listed here: not archived or deleted while it was being opened,
    /// and not a bot's own chat.
    func isListedRegular(_ id: String) -> Bool {
        regularState.chats.contains { $0.id == id } && !regularState.deletingIDs.contains(id)
            && !regularState.deletedIDs.contains(id) && !canonicalChatIDs.contains(id)
    }

    /// `force` reads it in whatever the list says of it: for a stored read that just failed,
    /// when the list's time may not have moved.
    func catchUpRegularShowing(force: Bool = false, recovering: Bool = false) {
        guard appMode == .chats, let chat = selectedRegularChat else { return }
        if let model = chats[ChatTarget.regularKey(chat.id)], !model.isWorking {
            let failed = if case .failed = model.phase { true } else { false }
            if force || (recovering && (failed || model.sendProblem != nil)) || regularState.shownThrough[chat.id].map({ $0 != (chat.lastActive ?? .distantPast) }) == true {
                Task { await model.load(ChatTarget(chat), from: self) }
            }
        }
        markSelectedRegularChatViewedIfNeeded()
    }

    func chatOpened(_ open: LiveChat, of target: ChatTarget, on client: GatewayClient) {
        switch target.kind {
        case .bot(let bot):
            chatOpened(open, of: bot, on: client)
        case .regular, .draft:
            // As for a bot: what the chat was already waiting on, and what came for it before
            // it was opened here, is put up in it.
            claim(open, for: target.key, profile: target.profile, in: chat(for: target), on: client) { target.storedChat }
        }
    }

    /// This app's turn in a chat has ended: its sidebar line is the gateway's again.
    func endLivePreview(_ sessionID: String) {
        regularState.previews[sessionID] = nil
    }

    func updateRegularChatPreview(_ sessionID: String, text: String, bumpLastActive: Bool = false) {
        let preview = Self.previewText(from: text)
        regularState.previews[sessionID] = preview
        if let idx = regularState.chats.firstIndex(where: { $0.id == sessionID }) {
            let existing = regularState.chats[idx]
            if bumpLastActive || !preview.isEmpty {
                regularState.chats[idx] = RegularChat(
                    id: existing.id,
                    profile: existing.profile,
                    title: existing.title,
                    preview: preview.isEmpty ? existing.preview : preview,
                    startedAt: existing.startedAt,
                    lastActive: bumpLastActive ? .now : existing.lastActive,
                    messageCount: max(1, existing.messageCount),
                    model: existing.model,
                    source: existing.source,
                    isPinned: existing.isPinned,
                    isArchived: existing.isArchived,
                    isUnread: existing.isUnread,
                    isHidden: existing.isHidden,
                    lineageRootID: existing.lineageRootID
                )
            }
        }
    }

    // MARK: - Connection Lifecycle & Loading

    func onGatewayConnected(client: GatewayClient, load: Int) async {
        bindRegularChats(to: client, in: load)
        loadGroups(on: client)
        async let asked: Void = noteProviderStatus(client: client, load: load)
        _ = await refreshRegularChats()
        await asked
    }

    /// A new load starts afresh. A new connection within one load (the gateway was out of
    /// reach for a moment) keeps the chats, the selection and the draft as they were.
    private func bindRegularChats(to client: GatewayClient, in load: Int) {
        if regularState.activeLoadCount != load {
            regularState.reset(bind: client, loadCount: load)
        } else if regularState.boundClient !== client {
            regularState.boundClient = client
            // What a gateway cannot do is asked of the new connection again.
            if regularState.phase == .unsupported { regularState.phase = .idle }
        }
    }

    func resetRegularChatsForSignOut() {
        regularState.reset()
    }

    @discardableResult
    public func refreshRegularChats() async -> Bool {
        let thisLoad = loadCount
        let beginning = regularState.refreshReadingsBegun + 1
        regularState.refreshReadingsBegun = beginning
        if regularState.phase == .idle { regularState.phase = .loading }
        var readingClient: GatewayClient?
        do {
            let client = try await client(in: thisLoad)
            guard thisLoad == loadCount else { return false }
            readingClient = client
            bindRegularChats(to: client, in: thisLoad)
            if regularState.phase == .unsupported { return false }
            let fetched = try await client.listRegularChats(profile: "default", limit: 80, offset: 0)
            guard thisLoad == loadCount, regularState.boundClient === client else { return false }
            guard beginning > regularState.refreshReadingShown else { return false }
            let recovering = regularState.listedClient !== client
            regularState.listedClient = client
            regularState.refreshReadingShown = beginning
            applyFetchedRegularChats(fetched)
            regularState.phase = .loaded
            if regularState.selection == nil {
                regularState.selection = regularOrder.first.map { .chat($0) } ?? .draft
            }
            retryPendingRegularNotification()
            if appMode == .chats, isLookedAt {
                catchUpRegularShowing(recovering: recovering)
            }
            waitingChanged()
            lookForRegularQuestions()
            return true
        } catch GatewayError.unsupported {
            guard thisLoad == loadCount, regularState.boundClient === readingClient,
                  beginning > regularState.refreshReadingShown else { return false }
            regularState.phase = .unsupported
            regularState.chats = []
            waitingChanged()
            return false
        } catch is CancellationError {
            return false
        } catch {
            guard thisLoad == loadCount, readingClient == nil || regularState.boundClient === readingClient,
                  beginning > regularState.refreshReadingShown else { return false }
            if regularState.chats.isEmpty {
                regularState.phase = .failed(text(for: error))
            }
            return false
        }
    }

    private func applyFetchedRegularChats(_ fetched: [RegularChat]) {
        let now = Date.now
        regularState.pinGuards = regularState.pinGuards.filter { $0.value.until > now }
        regularState.readGuards = regularState.readGuards.filter { $0.value.until > now }
        regularState.titleGuards = regularState.titleGuards.filter { $0.value.until > now }
        // The list asks for at least one stored message. If creation succeeded
        // but the first upload or submit failed, keep the draft reachable past
        // the usual grace period, until sent or cleared by the person.
        let previousPending = regularState.optimisticPending
        regularState.optimisticPending = previousPending.filter { id, pending in
            guard !regularState.deletedIDs.contains(id) else { return false }
            if pending.until > now { return true }
            guard let chat = chats[ChatTarget.regularKey(id)] else { return false }
            return chat.isWorking || !chat.messageDraft.isEmpty || !chat.attachments.isEmpty || chat.filesBeingRead > 0
        }

        // What the gateway says of a chat is shown, except while this app's own turn is
        // under way in it, whose words are newer than any reading.
        regularState.previews = regularState.previews.filter { chats[ChatTarget.regularKey($0.key)]?.isWorking == true }
        // A bot's permanent chat is never a regular chat, whatever it is titled.
        let canonical = canonicalChatIDs
        var merged: [RegularChat] = []
        var seenIDs: Set<String> = []
        for var chat in fetched where !regularState.deletedIDs.contains(chat.id) && !canonical.contains(chat.id) {
            seenIDs.insert(chat.id)
            if let pending = regularState.optimisticPending.removeValue(forKey: chat.id) {
                let serverTitle = chat.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if serverTitle.isEmpty || serverTitle == "New Session" {
                    chat = chat.renamed(to: pending.chat.title)
                }
            }
            if let titleGuard = regularState.titleGuards[chat.id] {
                chat = chat.renamed(to: titleGuard.value)
            }
            if let pinGuard = regularState.pinGuards[chat.id] {
                chat = chat.pinned(pinGuard.value)
            }
            if let readGuard = regularState.readGuards[chat.id] {
                chat = chat.markedUnread(readGuard.value)
            }
            merged.append(chat)
        }

        for (id, pending) in regularState.optimisticPending where !seenIDs.contains(id) {
            var chat = pending.chat
            if let titleGuard = regularState.titleGuards[id] { chat = chat.renamed(to: titleGuard.value) }
            if let pinGuard = regularState.pinGuards[id] { chat = chat.pinned(pinGuard.value) }
            if let readGuard = regularState.readGuards[id] { chat = chat.markedUnread(readGuard.value) }
            merged.append(chat)
        }
        for (id, chat) in regularState.openedFromSearch where !seenIDs.contains(id) && regularState.optimisticPending[id] == nil {
            guard !regularState.deletedIDs.contains(id), !canonical.contains(id) else { continue }
            var chat = chat
            if let titleGuard = regularState.titleGuards[id] { chat = chat.renamed(to: titleGuard.value) }
            if let pinGuard = regularState.pinGuards[id] { chat = chat.pinned(pinGuard.value) }
            if let readGuard = regularState.readGuards[id] { chat = chat.markedUnread(readGuard.value) }
            merged.append(chat)
        }
        // A kept chat the reading now reaches is kept still, as the gateway has it: others
        // may push it out of the newest again, and it stays for the app's run.
        for chat in merged where regularState.openedFromSearch[chat.id] != nil && seenIDs.contains(chat.id) {
            regularState.openedFromSearch[chat.id] = chat
        }

        regularState.chats = merged
        if case .chat(let id) = regularState.selection, previousPending[id] != nil,
           !merged.contains(where: { $0.id == id }) {
            // The last pick in an otherwise empty draft was removed. Let the
            // normal selection code choose from the refreshed list.
            regularState.selection = nil
        }
    }

    /// The stored ids of the bots' permanent chats, by every id the roster knows them by.
    var canonicalChatIDs: Set<String> {
        Set(bots.compactMap(\.chat).flatMap { [$0.id, $0.liveID] })
    }

    /// Opens a chat found by search. One the sidebar's reading does not reach is put in the
    /// list from what the search said of it, and kept there while the app runs.
    public func openSearchHit(_ id: String) {
        if !regularState.chats.contains(where: { $0.id == id }),
           let hit = regularState.searchResults.first(where: { $0.id == id }),
           !regularState.deletedIDs.contains(id), !canonicalChatIDs.contains(id) {
            let chat = RegularChat(
                id: hit.id, title: hit.title, preview: hit.snippet, lastActive: hit.lastActive,
                messageCount: 1, model: hit.model, source: hit.source.isEmpty ? "gui" : hit.source
            )
            regularState.openedFromSearch[id] = chat
            regularState.chats.append(chat)
        }
        // One this app will not list (deleted here, or a bot's own chat) is not turned to.
        guard regularState.chats.contains(where: { $0.id == id }) else { return }
        selectRegularChat(id)
    }

    /// A regular chat by its session, which may not be one the sidebar's reading reaches: it
    /// is then read from the gateway and kept in the list as one found by search is. Nil
    /// where there is no such chat to show.
    public func regularChat(bringingIn id: String) async throws -> RegularChat? {
        let thisLoad = loadCount
        let found = try await client(in: thisLoad).regularChat(id)
        guard thisLoad == loadCount else { throw CancellationError() }
        guard let found, !regularState.deletedIDs.contains(found.id), !canonicalChatIDs.contains(found.id) else { return nil }
        if let listed = regularState.chats.first(where: { $0.id == found.id }) { return listed }
        regularState.openedFromSearch[found.id] = found
        regularState.chats.append(found)
        // The first look for waiting questions skipped this chat outside the newest page.
        lookForRegularQuestions()
        return found
    }

    // MARK: - Draft Promotion & Mutations

    @discardableResult
    func promoteDraftChat(
        to open: LiveChat,
        profile: String = "default",
        client: GatewayClient,
        firstPrompt: String,
        modelLabel: String?
    ) -> RegularChat {
        let storedID = open.storedID ?? open.sessionID
        let targetKey = ChatTarget.regularKey(storedID)
        let model = chats.removeValue(forKey: ChatTarget.draftKey) ?? newChat(for: .draft(profile: profile))
        model.questions.owner = targetKey
        chats[targetKey] = model

        liveSessions = liveSessions.filter {
            $0.key == open.sessionID || ($0.value.bot != ChatTarget.draftKey && $0.value.bot != targetKey)
        }
        liveSessions[open.sessionID] = (targetKey, client)

        let title = Self.draftTitle(from: firstPrompt)
        let preview = Self.previewText(from: firstPrompt)
        let created = RegularChat(
            id: storedID,
            profile: profile,
            title: title,
            preview: preview,
            startedAt: .now,
            lastActive: .now,
            messageCount: 1,
            model: modelLabel ?? (regularState.draftCreation.map { $0.model?.model } ?? regularState.draftModel?.model),
            source: "gui",
            isPinned: false,
            isArchived: false,
            isUnread: false,
            isHidden: false,
            lineageRootID: nil
        )
        regularState.optimisticPending[created.id] = (created, Date.now.addingTimeInterval(20))
        // The level the chat was made with: after a first try whose answer was lost, the
        // picker may say another, which the chat does not have.
        if let reasoning = regularState.draftCreation.map({ $0.reasoning }) ?? regularState.draftReasoning {
            regularState.reasoningSaved[targetKey] = reasoning
        }
        if let idx = regularState.chats.firstIndex(where: { $0.id == created.id }) {
            regularState.chats[idx] = created
        } else {
            regularState.chats.insert(created, at: 0)
        }
        regularState.previews[created.id] = preview
        regularState.draftCreation = nil
        regularState.shownThrough[created.id] = created.lastActive ?? .distantPast
        // Only while the draft is still what is showing: someone who turned to another chat
        // while this one was being made stays there.
        if regularState.selection == .draft || regularState.selection == nil {
            chatSelection = .chat(created.id)
        }
        waitingChanged()
        return created
    }

    func markSelectedRegularChatViewedIfNeeded() {
        guard appMode == .chats, isLookedAt,
              case .chat(let id) = regularState.selection,
              let index = regularState.chats.firstIndex(where: { $0.id == id }) else { return }
        let chat = regularState.chats[index]
        guard showsDot(for: chat) else { return }
        // Marked unread by the person while it was showing: kept until they turn to it again.
        guard !regularState.keptUnread.contains(id) else { return }
        // Read only as far as its history is on screen: what was said elsewhere since is
        // read in first (`catchUpRegularShowing`), and an answer arriving live is noted as
        // read once the stored chat has taken its place.
        guard regularState.shownThrough[id] == (chat.lastActive ?? .distantPast) else { return }
        // Refused three times over for the same rows: left until more is said or shown.
        if let refused = regularState.readRefusals[id], refused.count >= 3,
           refused.row == chats[ChatTarget.regularKey(id)]?.newestStoredRow { return }
        Task { [weak self] in
            await self?.markRegularChatSilently(chat, unread: false)
        }
    }

    private func markRegularChatSilently(_ chat: RegularChat, unread: Bool) async {
        // One at a time per chat: the check below reads the list again, which asks for this.
        guard regularState.silentlyMarking.insert(chat.id).inserted else { return }
        defer { regularState.silentlyMarking.remove(chat.id) }
        let thisLoad = loadCount
        let askNo = regularState.nextGuardNumber()
        regularState.readGuards[chat.id] = .init(value: unread, until: Date.now.addingTimeInterval(10), number: askNo)
        updateRegularChatInList(chat.id) { $0.markedUnread(unread) }
        do {
            let client = try await client(in: thisLoad)
            // Read only if, after the gateway's fence is taken, the chat's newest stored row
            // is still the newest one on screen in front of the person: asked of the chat
            // itself, never of the list, which may be an older reading. A fence taken first
            // means anything said after it makes the gateway refuse the write.
            let key = ChatTarget.regularKey(chat.id)
            var newestShown: Int?
            var wasShown = false
            let written = try await client.markRegularChatRead(chat.id, profile: chat.profile) { @MainActor [weak self] in
                guard let self, let model = self.chats[key], !model.isWorking else { return false }
                guard let rows = try? await client.chatMessages(sessionID: chat.id, profile: chat.profile, limit: 1) else { return false }
                guard thisLoad == self.loadCount, self.appMode == .chats, self.isLookedAt,
                      self.regularState.selection == .chat(chat.id), !model.isWorking else { return false }
                // As shown now, after the wait: the chat may have been read in again meanwhile.
                newestShown = model.newestStoredRow
                if rows.last?.id == model.newestStoredRow {
                    wasShown = true
                    return true
                }
                // More was said: it is read in, and noted as read once it is on screen. Not
                // for ever: a reading that brings the same last row three times is left.
                let before = self.regularState.readRefusals[chat.id]
                let count = before?.row == newestShown ? (before?.count ?? 0) + 1 : 1
                self.regularState.readRefusals[chat.id] = (newestShown, count)
                if count < 3 { Task { await model.load(ChatTarget(chat), from: self) } }
                return false
            }
            if thisLoad == loadCount {
                // What the gateway says from here on is shown: something said just after is
                // unread again, and is noted as read once it is on screen.
                if regularState.readGuards[chat.id]?.number == askNo { regularState.readGuards[chat.id] = nil }
                if written {
                    regularState.readRefusals[chat.id] = nil
                    _ = await refreshRegularChats()
                } else {
                    updateRegularChatInList(chat.id) { $0.markedUnread(true) }
                    if wasShown {
                        // The gateway refused though nothing new is stored (a turn under way,
                        // perhaps). Tried again a moment later, thrice at most for the same rows.
                        let before = regularState.readRefusals[chat.id]
                        regularState.readRefusals[chat.id] = (newestShown, before?.row == newestShown ? (before?.count ?? 0) + 1 : 1)
                        Task { [weak self] in
                            try? await Task.sleep(for: .seconds(2))
                            self?.catchUpRegularShowing()
                        }
                    }
                }
            }
        } catch {
            guard thisLoad == loadCount else { return }
            if regularState.readGuards[chat.id]?.number == askNo {
                regularState.readGuards[chat.id] = nil
                updateRegularChatInList(chat.id) { $0.markedUnread(chat.isUnread) }
            }
        }
    }

    public func markRegularChat(_ chat: RegularChat, unread: Bool) async -> String? {
        guard !regularState.deletingIDs.contains(chat.id) else { return nil }
        let thisLoad = loadCount
        let askNo = regularState.nextGuardNumber()
        regularState.readGuards[chat.id] = .init(value: unread, until: Date.now.addingTimeInterval(10), number: askNo)
        updateRegularChatInList(chat.id) { $0.markedUnread(unread) }
        // Asked for on the chat that is showing: being on screen does not take it off again.
        if unread, regularState.selection == .chat(chat.id) {
            regularState.keptUnread.insert(chat.id)
        } else {
            regularState.keptUnread.remove(chat.id)
        }
        do {
            let client = try await client(in: thisLoad)
            try await client.updateRegularChat(chat.id, profile: chat.profile, unread: unread)
            if thisLoad == loadCount {
                // As for a silent mark: once the gateway has it read, something said just
                // after is unread again.
                if !unread, regularState.readGuards[chat.id]?.number == askNo { regularState.readGuards[chat.id] = nil }
                _ = await refreshRegularChats()
            }
            return nil
        } catch GatewayError.unsupported {
            if thisLoad == loadCount {
                regularState.cannotMutate = true
                if regularState.readGuards[chat.id]?.number == askNo {
                    regularState.readGuards[chat.id] = nil
                    updateRegularChatInList(chat.id) { $0.markedUnread(chat.isUnread) }
                }
            }
            return "This gateway doesn't let this app update chats."
        } catch {
            if thisLoad == loadCount, regularState.readGuards[chat.id]?.number == askNo {
                regularState.readGuards[chat.id] = nil
                updateRegularChatInList(chat.id) { $0.markedUnread(chat.isUnread) }
                _ = await refreshRegularChats()
            }
            return "Couldn't update that chat. \(text(for: error))"
        }
    }

    public func pinRegularChat(_ chat: RegularChat, _ pinned: Bool) async -> String? {
        guard !regularState.deletingIDs.contains(chat.id) else { return nil }
        let thisLoad = loadCount
        let askNo = regularState.nextGuardNumber()
        regularState.pinGuards[chat.id] = .init(value: pinned, until: Date.now.addingTimeInterval(10), number: askNo)
        updateRegularChatInList(chat.id) { $0.pinned(pinned) }
        do {
            let client = try await client(in: thisLoad)
            try await client.updateRegularChat(chat.id, profile: chat.profile, pinned: pinned)
            if thisLoad == loadCount {
                _ = await refreshRegularChats()
            }
            return nil
        } catch GatewayError.unsupported {
            if thisLoad == loadCount {
                regularState.cannotMutate = true
                if regularState.pinGuards[chat.id]?.number == askNo {
                    regularState.pinGuards[chat.id] = nil
                    updateRegularChatInList(chat.id) { $0.pinned(chat.isPinned) }
                }
            }
            return "This gateway doesn't let this app pin chats."
        } catch {
            if thisLoad == loadCount, regularState.pinGuards[chat.id]?.number == askNo {
                regularState.pinGuards[chat.id] = nil
                updateRegularChatInList(chat.id) { $0.pinned(chat.isPinned) }
                _ = await refreshRegularChats()
            }
            return "Couldn't update that chat. \(text(for: error))"
        }
    }

    public func renameRegularChat(_ chat: RegularChat, to newTitle: String) async -> String? {
        guard !regularState.deletingIDs.contains(chat.id) else { return nil }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != chat.title else { return nil }
        // Hermes knows a bot's permanent chat by this exact title.
        guard trimmed != botChatTitle else {
            return "\u{201C}\(botChatTitle)\u{201D} is the name of a bot's own chat. Choose another name."
        }
        let thisLoad = loadCount
        let askNo = regularState.nextGuardNumber()
        regularState.titleGuards[chat.id] = .init(value: trimmed, until: Date.now.addingTimeInterval(10), number: askNo)
        updateRegularChatInList(chat.id) { $0.renamed(to: trimmed) }
        do {
            let client = try await client(in: thisLoad)
            try await client.updateRegularChat(chat.id, profile: chat.profile, title: trimmed)
            if thisLoad == loadCount {
                _ = await refreshRegularChats()
            }
            return nil
        } catch GatewayError.unsupported {
            if thisLoad == loadCount {
                regularState.cannotMutate = true
                if regularState.titleGuards[chat.id]?.number == askNo {
                    regularState.titleGuards[chat.id] = nil
                    updateRegularChatInList(chat.id) { $0.renamed(to: chat.title) }
                }
            }
            return "This gateway doesn't let this app rename chats."
        } catch {
            if thisLoad == loadCount, regularState.titleGuards[chat.id]?.number == askNo {
                regularState.titleGuards[chat.id] = nil
                updateRegularChatInList(chat.id) { $0.renamed(to: chat.title) }
                _ = await refreshRegularChats()
            }
            return "Couldn't rename that chat. \(text(for: error))"
        }
    }

    public func archiveRegularChat(_ chat: RegularChat) async -> String? {
        guard !regularState.deletingIDs.contains(chat.id) else { return nil }
        let thisLoad = loadCount
        let replacement = nextRegularSelection(excluding: chat.id)
        regularState.deletingIDs.insert(chat.id)
        if regularState.selection == .chat(chat.id) {
            chatSelection = replacement
        }
        waitingChanged()
        do {
            let key = ChatTarget.regularKey(chat.id)
            _ = await regularState.settingsSaving[key]?.value
            let client = try await client(in: thisLoad)
            try await client.updateRegularChat(chat.id, profile: chat.profile, archived: true)
            guard thisLoad == loadCount else { return nil }
            regularState.deletingIDs.remove(chat.id)
            forgetRegularChat(chat.id)
            _ = await refreshRegularChats()
            return nil
        } catch {
            guard thisLoad == loadCount else { return nil }
            regularState.deletingIDs.remove(chat.id)
            waitingChanged()
            return "Couldn't archive the chat. \(text(for: error))"
        }
    }

    public func deleteRegularChat(_ chat: RegularChat) async -> String? {
        guard !regularState.deletingIDs.contains(chat.id) else { return nil }
        let thisLoad = loadCount
        let replacement = nextRegularSelection(excluding: chat.id)
        regularState.deletingIDs.insert(chat.id)
        if regularState.selection == .chat(chat.id) {
            chatSelection = replacement
        }
        waitingChanged()
        defer {
            if thisLoad == loadCount {
                regularState.deletingIDs.remove(chat.id)
                waitingChanged()
            }
        }
        do {
            let key = ChatTarget.regularKey(chat.id)
            _ = await regularState.settingsSaving[key]?.value
            let client = try await client(in: thisLoad)
            try await client.deleteRegularChat(chat.id, profile: chat.profile)
        } catch {
            guard thisLoad == loadCount else { return nil }
            let unclear: Bool
            switch error {
            case GatewayError.timedOut, GatewayError.connectionLost:
                unclear = true
            default:
                unclear = false
            }
            if unclear {
                // The list cannot say: it holds only the newest chats. The chat itself is asked about.
                let exists: Bool? = await {
                    guard let client = try? await self.client(in: thisLoad) else { return nil }
                    return (try? await client.regularChatExists(chat.id, profile: chat.profile)) ?? nil
                }()
                guard thisLoad == loadCount else { return nil }
                switch exists {
                case false?:
                    forgetRegularChat(chat.id)
                    _ = await refreshRegularChats()
                    return nil
                case true?:
                    return "The gateway didn't finish deleting the chat. It is still there."
                case nil:
                    return "The gateway didn't answer, so the chat may or may not be deleted."
                }
            }
            if case GatewayError.unsupported = error {
                regularState.cannotMutate = true
                return "Deleting chats isn't supported on this gateway."
            }
            return "Couldn't delete the chat. \(text(for: error))"
        }
        guard thisLoad == loadCount else { return nil }
        forgetRegularChat(chat.id)
        _ = await refreshRegularChats()
        return nil
    }

    public func branchRegularChat(_ chat: RegularChat) async -> String? {
        guard !regularState.deletingIDs.contains(chat.id) else { return nil }
        let thisLoad = loadCount
        do {
            let client = try await client(in: thisLoad)
            let branched = try await client.branchRegularChat(chat.id, profile: chat.profile)
            guard thisLoad == loadCount else { return nil }
            let storedID = branched.storedID ?? branched.sessionID
            let branchTitle = "\(rowTitle(for: chat)) (Branch)"
            let placeholder = RegularChat(
                id: storedID,
                profile: chat.profile,
                title: branchTitle,
                preview: rowPreview(for: chat),
                startedAt: .now,
                lastActive: .now,
                messageCount: max(1, chat.messageCount),
                model: chat.model,
                source: "gui",
                isPinned: false,
                isArchived: false,
                isUnread: false,
                isHidden: false,
                lineageRootID: chat.lineageRootID ?? chat.id
            )
            regularState.optimisticPending[placeholder.id] = (placeholder, Date.now.addingTimeInterval(20))
            regularState.chats.insert(placeholder, at: 0)
            appMode = .chats
            chatSelection = .chat(storedID)
            Task { [weak self] in _ = await self?.refreshRegularChats() }
            return nil
        } catch GatewayError.unsupported {
            if thisLoad == loadCount { regularState.cannotBranch = true }
            return "Branching chats isn't supported on this gateway."
        } catch {
            return "Couldn't branch the chat. \(text(for: error))"
        }
    }

    private func forgetRegularChat(_ id: String) {
        let key = ChatTarget.regularKey(id)
        regularState.deletedIDs.insert(id)
        regularState.optimisticPending[id] = nil
        regularState.openedFromSearch[id] = nil
        regularState.shownThrough[id] = nil
        regularState.chats.removeAll { $0.id == id }
        regularState.previews[id] = nil
        regularState.pinGuards[id] = nil
        regularState.readGuards[id] = nil
        regularState.titleGuards[id] = nil
        regularState.settingsSaving[key] = nil
        regularState.reasoningSaved[key] = nil
        regularState.modelSavesMade[key] = nil
        chats[key]?.questions.onChange = nil
        chats[key]?.abandon()
        chats[key] = nil
        liveSessions = liveSessions.filter { $0.value.bot != key }
        connectionMemory.forget(owner: key)
        if regularState.selection == .chat(id) {
            chatSelection = regularOrder.first.map { .chat($0) } ?? .draft
        }
        waitingChanged()
    }

    private func nextRegularSelection(excluding id: String) -> ChatSelection {
        let ordered = regularOrder
        guard let idx = ordered.firstIndex(of: id) else {
            return ordered.first.map { .chat($0) } ?? .draft
        }
        let nextIdx = ordered.index(after: idx)
        if nextIdx < ordered.endIndex {
            return .chat(ordered[nextIdx])
        }
        if idx > ordered.startIndex {
            return .chat(ordered[ordered.index(before: idx)])
        }
        return .draft
    }

    private func updateRegularChatInList(_ id: String, _ transform: (RegularChat) -> RegularChat) {
        if let idx = regularState.chats.firstIndex(where: { $0.id == id }) {
            regularState.chats[idx] = transform(regularState.chats[idx])
        }
        // One kept from a search is put in the list from this copy at every reading.
        if let kept = regularState.openedFromSearch[id] { regularState.openedFromSearch[id] = transform(kept) }
    }

    // MARK: - Search

    public func searchRegularChats(_ query: String) {
        regularState.searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, regularState.phase != .unsupported else {
            regularState.searchGeneration += 1
            regularState.searchResults = []
            regularState.isSearching = false
            return
        }
        let thisLoad = loadCount
        regularState.searchGeneration += 1
        let gen = regularState.searchGeneration
        regularState.isSearching = true
        regularState.searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self, thisLoad == self.loadCount, gen == self.regularState.searchGeneration else { return }
            do {
                let client = try await self.client(in: thisLoad)
                let results = try await client.searchRegularChats(query: trimmed, profile: "default", limit: 12)
                guard thisLoad == self.loadCount, gen == self.regularState.searchGeneration else { return }
                let canonical = self.canonicalChatIDs
                let visible = results.filter { !self.regularState.deletedIDs.contains($0.id) && !canonical.contains($0.id) }
                self.regularState.searchResults = visible
                self.regularState.isSearching = false
            } catch {
                guard thisLoad == self.loadCount, gen == self.regularState.searchGeneration else { return }
                self.regularState.isSearching = false
            }
        }
    }

    // MARK: - Per-Chat Model, Reasoning & Usage

    func answered(_ target: ChatTarget) {
        switch target.kind {
        case .bot(let bot): answered(bot)
        case .regular, .draft: answered(forKey: target.key)
        }
    }

    func lastSoulSave(for target: ChatTarget) -> Int? {
        if case .bot(let bot) = target.kind { return lastSoulSave(for: bot) }
        return nil
    }

    func personalitySettled(for target: ChatTarget) async {
        if case .bot(let bot) = target.kind {
            await personalitySettled(for: bot)
        }
    }

    func hasChatRecord(for target: ChatTarget) -> Bool {
        switch target.kind {
        case .bot(let bot):
            (bots.first { $0.id == bot.id }?.chat ?? bot.chat) != nil
        case .regular(let chat):
            regularState.chats.contains { $0.id == chat.id } || !regularState.deletedIDs.contains(chat.id)
        case .draft:
            false
        }
    }

    public func modelOptions(for target: ChatTarget) async -> ModelOptions? {
        await modelsRead(for: target)?.options
    }

    public func usage(of target: ChatTarget) async -> ChatUsage? {
        await chats[target.key]?.usage(for: target)
    }

    public func modelSaves(of target: ChatTarget) -> Int {
        switch target.kind {
        case .bot(let bot): modelSaves(of: bot)
        case .regular, .draft: regularState.modelSavesMade[target.key] ?? 0
        }
    }

    public func modelsRead(for target: ChatTarget) async -> (options: ModelOptions, savesBefore: Int)? {
        switch target.kind {
        case .bot(let bot):
            return await modelsRead(for: bot)
        case .regular, .draft:
            // A chat's model is the session's: a gateway that will not write a bot's may
            // still take it, so the bots' refusal says nothing here.
            guard !regularState.cannotPickModel else { return nil }
            let thisLoad = loadCount
            _ = await regularState.settingsSaving[target.key]?.value
            let savesBefore = modelSaves(of: target)
            do {
                let options = try await client(in: thisLoad).modelOptions(forBot: target.profile)
                return options.providers.isEmpty ? nil : (options, savesBefore)
            } catch GatewayError.unsupported {
                if thisLoad == loadCount { regularState.cannotPickModel = true }
                return nil
            } catch {
                return nil
            }
        }
    }

    public func reasoning(of target: ChatTarget) async -> ReasoningLevel? {
        switch target.kind {
        case .bot(let bot):
            return await reasoning(of: bot)
        case .draft:
            if let saved = regularState.draftReasoning { return saved }
            guard !cannotSetReasoning else { return nil }
            let thisLoad = loadCount
            return try? await client(in: thisLoad).reasoning(ofBot: target.profile)
        case .regular(let chat):
            // A chat's level is the session's: a gateway that keeps no settings per bot may
            // still take it, so the bots' refusal says nothing here.
            guard !regularState.cannotSetReasoning else { return nil }
            let thisLoad = loadCount
            _ = await regularState.settingsSaving[target.key]?.value
            if let cached = regularState.reasoningSaved[target.key] { return cached }
            do {
                // Only a chat already open here can say: opening one only to ask would start
                // its agent. Until then the level shown is the one new chats start with.
                let client = try await client(in: thisLoad)
                guard let open = chats[target.key]?.liveChat(on: client) else {
                    return try? await client.reasoning(ofBot: chat.profile)
                }
                let level = try await client.sessionReasoning(in: open, profile: chat.profile)
                if let level, thisLoad == loadCount {
                    regularState.reasoningSaved[target.key] = level
                }
                return level
            } catch GatewayError.unsupported {
                if thisLoad == loadCount { regularState.cannotSetReasoning = true }
                return nil
            } catch {
                return nil
            }
        }
    }

    public func setModel(
        _ choice: ModelChoice,
        for target: ChatTarget,
        confirmed: Bool = false,
        confirmToken: String? = nil
    ) async -> RegularModelSaving {
        switch target.kind {
        case .bot(let bot):
            switch await setModel(choice, for: bot, confirmed: confirmed) {
            case .saved: return .saved
            case .needsConfirming(let msg): return .needsConfirming(msg, token: nil)
            case .failed(let msg): return .failed(msg)
            }
        case .draft:
            regularState.draftModel = choice
            regularState.modelSavesMade[target.key, default: 0] += 1
            return .saved
        case .regular(let chat):
            guard !regularState.deletingIDs.contains(chat.id) else {
                return .failed("This chat is being deleted.")
            }
            let thisLoad = loadCount
            let outcome: RegularModelSaving = await oneAtATimeRegular(for: target.key) { [weak self] in
                guard let self else { return .failed("") }
                do {
                    let client = try await self.client(in: thisLoad)
                    let open = try await self.openRegularSession(for: chat, in: thisLoad)
                    switch try await client.setSessionModel(
                        choice, in: open, profile: chat.profile, confirmed: confirmed, confirmToken: confirmToken
                    ) {
                    case .saved:
                        if thisLoad == self.loadCount {
                            self.updateRegularChatInList(chat.id) { $0.running(choice.model, on: choice.provider) }
                            self.regularState.modelSaved[chat.id] = choice
                            self.regularState.modelSavesMade[target.key, default: 0] += 1
                        }
                        return .saved
                    case .needsConfirming(let msg, let token):
                        return .needsConfirming(msg, token: token)
                    }
                } catch GatewayError.unsupported {
                    if thisLoad == self.loadCount { self.regularState.cannotPickModel = true }
                    return .failed("This gateway doesn't let this app change a chat's model.")
                } catch {
                    return .failed("Couldn't save that. \(self.text(for: error))")
                }
            }
            if outcome == .saved, thisLoad == loadCount {
                _ = await refreshRegularChats()
            }
            return outcome
        }
    }

    public func setReasoning(_ level: ReasoningLevel, for target: ChatTarget) async -> String? {
        switch target.kind {
        case .bot(let bot):
            return await setReasoning(level, for: bot)
        case .draft:
            regularState.draftReasoning = level
            return nil
        case .regular(let chat):
            guard !regularState.deletingIDs.contains(chat.id) else { return "This chat is being deleted." }
            let thisLoad = loadCount
            return await oneAtATimeRegular(for: target.key) { [weak self] in
                guard let self else { return nil }
                do {
                    let client = try await self.client(in: thisLoad)
                    let open = try await self.openRegularSession(for: chat, in: thisLoad)
                    try await client.setSessionReasoning(level, in: open, profile: chat.profile)
                    if thisLoad == self.loadCount {
                        self.regularState.reasoningSaved[target.key] = level
                    }
                    return nil
                } catch GatewayError.unsupported {
                    if thisLoad == self.loadCount { self.regularState.cannotSetReasoning = true }
                    return "This gateway doesn't let this app change how hard a chat thinks."
                } catch GatewayError.rejected(code: 4030, _) {
                    return "An administrator has fixed how hard this chat thinks, so it can't be changed here."
                } catch {
                    return "Couldn't save that. \(self.text(for: error))"
                }
            }
        }
    }

    /// The chat open on the connection in use: the one its screen holds if that was opened
    /// on this connection, or opened now and taken up as any opening is.
    private func openRegularSession(for chat: RegularChat, in thisLoad: Int) async throws -> LiveChat {
        let client = try await client(in: thisLoad)
        let target = ChatTarget(chat)
        return try await self.chat(for: target).liveChat(of: target, on: client, through: self)
    }

    private func oneAtATimeRegular<T: Sendable>(
        for key: String,
        _ work: @escaping @MainActor () async -> T
    ) async -> T {
        let earlier = regularState.settingsSaving[key]
        let task = Task { @MainActor in
            _ = await earlier?.value
            return await work()
        }
        regularState.settingsSaving[key] = Task { _ = await task.value }
        return await task.value
    }

    // MARK: - Title & Preview Formatting

    static func draftTitle(from prompt: String) -> String {
        let singleLine = previewText(from: prompt)
        guard !singleLine.isEmpty else { return "New Chat" }
        if singleLine.count <= 48 { return singleLine }
        return String(singleLine.prefix(48)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    static func previewText(from raw: String) -> String {
        let single = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return single.count > 120 ? String(single.prefix(120)) + "…" : single
    }
}
