#if canImport(AppKit)
import AppKit
#endif
import Foundation
import HermesBotUI
import HermesKit
import Observation

@MainActor
@Observable
public final class RosterModel {
    public enum Phase: Equatable {
        /// No gateway has been set up yet.
        case needsSetup
        case loading
        case loaded
        case failed(String)
    }

    public internal(set) var macLink = MacLink()
    public internal(set) var deviceConnections: DeviceConnections?
    public var inviteDeviceSources = false

    public private(set) var phase = Phase.loading
    /// An interrupted live connection leaves the current roster and chats in place.
    /// Only a fresh listing from the current connection clears the interruption.
    public enum ConnectionIssue: Sendable, Equatable { case reconnecting, offline }
    public private(set) var connectionIssue: ConnectionIssue?
    public private(set) var recoveries = 0
    @ObservationIgnored private var interruption: Task<Void, Never>?
    @ObservationIgnored private var retrying = false
    /// Settings → Plugins for this connection, kept past Settings closing so a restart owed is not forgotten.
    @ObservationIgnored var plugins: PluginsModel?
    /// Settings → Browser for this connection, kept across Settings visits so the row summary and installs stay current.
    /// Shared across Settings → Browser and the quiet first-browser-use prompt for the current gateway session.
    var browserSettings: BrowserSettingsModel?
    @ObservationIgnored var browserCheckTask: Task<Void, Never>?
    private var retryableLaunch = false

    private func interrupted(in load: Int) {
        guard phase == .loaded, loadCount == load, !tokenRefused, interruption == nil else { return }
        interruption = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled, self?.loadCount == load, self?.phase == .loaded else { return }
                self?.connectionIssue = .reconnecting
                try await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, self?.loadCount == load, self?.phase == .loaded else { return }
                self?.connectionIssue = .offline
            } catch {}
        }
    }

    private func resetInterruption() {
        interruption?.cancel()
        interruption = nil
        connectionIssue = nil
    }

    /// No reload or resubmission. The connection and the first refresh are
    /// shared even if network recovery and a tap arrive at the same time.
    public func retryConnection() async {
        guard !retrying, !tokenRefused else { return }
        if case .failed = phase, retryableLaunch {
            await load()
            return
        }
        guard phase == .loaded, client != nil else { return }
        let load = loadCount
        retrying = true
        if connectionIssue == .offline { connectionIssue = .reconnecting }
        defer { if load == loadCount { retrying = false } }
        if await refreshBots() {
            guard load == loadCount else { return }
            if regularState.phase != .loaded { _ = await refreshRegularChats() }
        } else if load == loadCount, interruption != nil, !tokenRefused {
            connectionIssue = .offline
        }
    }

    public private(set) var bots: [Bot] = []
    /// Each bot's face, worked out once per load rather than on every redraw.
    public private(set) var looks: [Bot.ID: AvatarLook] = [:]
    /// The last thing said in each bot's chat as one plain line, worked out once per load.
    public private(set) var previews: [Bot.ID: String] = [:]
    public var selectedID: Bot.ID? {
        didSet {
            // Turning to a bot puts a group chat away, also when it is the bot behind it.
            let leftGroup = selectedID != nil && leaveGroup()
            guard selectedID != oldValue else { return }
            // Leaving a group has noted it already, and may since have counted it as read.
            if !leftGroup { noteReadMark() }
            // A bot left because it went (deleted here or elsewhere) is not a way back. One
            // still being deleted is kept: going back passes over it while it is going, and
            // finds it again if the gateway would not delete it.
            if !isGoingThroughHistory, let oldValue, bots.contains(where: { $0.id == oldValue }) {
                history.left(oldValue)
            }
            // The one turned away from may have something not yet seen; the one turned to is being looked at.
            refreshUnread()
            readSelected()
            lookedAgain()
            if botIsLookedAt, let selectedID { alerts.clearBot(selectedID) }
        }
    }
    /// Bots that have said something since their chat was last looked at.
    public private(set) var unread: Set<Bot.ID> = []
    /// Incremented when the person opens a bot from a system notification, so panels close.
    public private(set) var notificationOpens = 0
    /// Bot clicked in a notification before the roster loaded, selected once it does.
    private var pendingNotificationBotID: Bot.ID?
    /// Reopens the main window if the person closed it and clicked a system notification.
    public var reopenMainWindow: (() -> Void)? {
        get { alerts.onReopenWindow }
        set { alerts.onReopenWindow = newValue }
    }
    /// Tells the person outside the app when a bot is waiting on them while not in front.
    private let alerts: WaitingAlerts
    /// Questions already seen on this gateway (bounded), so reconnects or switching away do not re-alert.
    private var seenQuestions: [String] = []
    private var seenQuestionSet: Set<String> = []
    /// The selected bot's chat is the one in front of the person: the window is in front and
    /// it shows Bots. While it shows Chats the bot's chat is not on screen, so nothing said
    /// in it is read in or counted as read.
    var botIsLookedAt: Bool { isLookedAt && appMode == .bots && groupState.selectedID == nil }
    /// The window is in front, so the chat showing is being looked at.
    public var isLookedAt = true {
        didSet {
            guard isLookedAt != oldValue else { return }
            refreshUnread()
            if isLookedAt {
                // Its window may have been closed meanwhile, and what was said read in.
                noteReadMark()
                // Brought back to the front: a chat marked unread while showing is looked at.
                regularState.keptUnread = []
                catchUpShowing()
                lookedAgain()
                // No bot's chat is on screen while Chats are showing: its notices stay.
                alerts.appCameForward(selectedBotID: showingGroup.map { Self.groupKey($0.id) } ?? (botIsLookedAt ? selectedID : nil))
                groupBackInSight()
            }
        }
    }
    /// Checks a potentially stale socket after Mac wake or a network path change, even when
    /// no window is in front (`!isLookedAt`).
    public func checkConnection() {
        if retryableLaunch, case .failed = phase {
            let load = loadCount
            Task { if loadCount == load { await retryConnection() } }
            return
        }
        if keepsSynced, tokenRefused {
            Task { if await letBackIn() { await load() } }
        }
        guard phase == .loaded, !tokenRefused, let client else { return }
        if deviceConnections?.pluginPending == true {
            Task { await self.retryPendingDeviceSources() }
        }
        refreshSoon()
        if isWatchedClientAlive {
            Task { await client.checkAfterIdle() }
        }
    }

    /// The app has come to the front: what was read, marked or named on another device
    /// meanwhile is read in, since the gateway sends no word of it.
    public func cameToFront() {
        checkConnection()
        guard phase == .loaded, !tokenRefused, let client, isWatchedClientAlive else { return }
        askAgain(on: client, in: loadCount, includingOpen: true)
        resumePendingPhoneTurns(on: client, in: loadCount)
        refreshGroups()
        // Always re-read the currently visible chat on foreground so messages sent from another
        // device are pulled even when the roster's `lastActive` timestamp looks unchanged.
        catchUpShowing(force: true)
        catchUpRegularShowing(force: true)
    }

    /// How far each chat has been read: the later of what the gateway holds for us and what
    /// has been looked at since.
    private var readThrough: [Bot.ID: Date] = [:]
    /// Savings of how far a chat has been read, each waiting a moment for more to come.
    private var readSaves: [Bot.ID: Task<Void, Never>] = [:]
    /// The listening for the gateway's notices that chats have changed.
    private var watching: Task<Void, Never>?
    /// The connection the watch is on.
    private var watchedClient: GatewayClient?
    /// False once the watched connection's event stream has ended.
    private var isWatchedClientAlive = false
    /// Incremented once each new live GatewayClient completes its first `listBots()`
    /// (so `installID` and the session-authority greeting are settled) so MacLink re-prepares
    /// and restarts listeners reliably after reconnects, server restarts or sleep/wake.
    public private(set) var connectionGeneration = 0
    /// The client for which `connectionGeneration` was last bumped.
    private weak var readyClient: GatewayClient?
    /// Marks a connected client as ready once its first `listBots()` has succeeded.
    private func markConnectionReady(_ current: GatewayClient) {
        guard client === current, readyClient !== current else { return }
        readyClient = current
        connectionGeneration += 1
        resumePendingPhoneTurns(on: current, in: loadCount)
    }
    /// Kept for as long as the roster lives: the connection also carries the bots' events.
    private var client: GatewayClient? {
        didSet {
            if oldValue !== client {
                readyClient = nil
                macLink.reset(preserveBrowser: true)
                oldValue?.setBeforeOpenChat(nil)
                client?.setBeforeOpenChat { [weak self] current, session, profile in
                    await self?.reattachPhoneTurns(on: current, session: session, profile: profile)
                }
            }
        }
    }
    /// Whether this gateway still has no model provider, so setup asks for one before the chats.
    public private(set) var needsProvider = false
    /// The provider question has been neither answered nor given up on, so the window covers
    /// the roster rather than flashing it before the provider step.
    public private(set) var providerUnsettled = false
    /// Caps how long a silent gateway can hold that look.
    private var providerUnsettledTask: Task<Void, Never>?
    /// This gateway was already asked, so a reconnect or reload in this run does not ask again.
    private var providerAskedThisRun = false
    /// The person chose to skip this gateway's missing provider in this run.
    private var providerSkippedThisRun = false
    /// The gateway answered whether it has a provider, so Settings can offer another.
    public private(set) var canAddProvider = false
    /// What the gateway last answered to the provider question; nil while unknown.
    private var providerWasConfigured: Bool?
    private var providerStatusRefresh: Task<Void, Never>?
    /// The client a browser sign-in began on, so its poll, submit and cancel stay there.
    private var providerSignInClients: [String: (load: Int, client: GatewayClient, givesModel: Bool)] = [:]
    private var providerApprovals: [String: Task<Void, Never>] = [:]
    /// This provider step was opened from Settings rather than a first connection.
    public private(set) var providerAddedFromSettings = false
    /// First-run setup or the provider question covers the whole window.
    public var setupCoversWindow: Bool { showsSetup || needsProvider || isSettlingIn }
    /// Setup is what shows: no gateway yet, or the sign-in to this one is being made again.
    public var showsSetup: Bool { phase == .needsSetup || signInAsked?.again == true }
    /// What is to show is not known for a moment yet, so nothing shows that might be taken away.
    public var isSettlingIn: Bool { providerUnsettled || isTakingSynced }

    /// The gateways the person's other devices connected to, as setup offers them.
    public internal(set) var syncedOffers: [SyncedOffer] = []
    /// A device with no gateway yet is looking to its person's others for one.
    public internal(set) var isTakingSynced = false
    @ObservationIgnored var takingSynced: Task<Void, Never>?
    /// A sign-in setup should open on, rather than on its first step.
    public internal(set) var signInAsked: SignInAsked?
    /// What iCloud held for a gateway and the gateway would not take, by its address.
    @ObservationIgnored var refusedSecrets: [String: String] = [:]
    /// The letting back in with what iCloud holds, while it runs, and when it last did it.
    @ObservationIgnored var lettingBackIn: Task<Bool, Never>?
    /// Dual-address failover (e.g. LAN ↔ Tailscale for the same installID), while it runs, and when it last switched.
    @ObservationIgnored var failingOver: Task<Bool, Never>?
    @ObservationIgnored var failoverAt: Date?
    /// Consecutive unauthorized failures on an already-loaded token session before latching `tokenRefused`.
    @ObservationIgnored private var consecutiveUnauthorized = 0
    /// The gateway is being asked what signing in again to it takes.
    public internal(set) var isCheckingSignIn = false
    /// Signing in again was asked for and the gateway could not be reached.
    var couldNotSignIn = false
    @ObservationIgnored var letBackInAt: Date?
    /// The person's iCloud Keychain, where the app may keep gateways there. Read and written
    /// only by `keeper`.
    private let synced: SyncedGatewayStore?
    var keepsSynced: Bool { synced != nil }
    func syncs(_ address: String) -> Bool { synced?.takes(address) == true }
    /// A gateway given outright, which is used and never saved: tests pass one, and
    /// `HERMES_URL` with `HERMES_TOKEN` in the environment is one for development.
    private let given: SavedGateway?
    let store: GatewayStore
    /// Where the bots are, to show the person. Nil until a gateway is set up.
    public internal(set) var gatewayAddress: String?
    /// The person's own name for the gateway, if they gave it one.
    public private(set) var gatewayNickname: String?
    /// What the gateway is called wherever it is shown: its nickname, or else its address.
    public var gatewayName: String? { gatewayNickname ?? gatewayAddress }

    /// Called synchronously on `@MainActor` as soon as an outbound send begins so iOS can
    /// acquire a UIKit background task before the send yields on an immediate Send → Lock.
    public var onOutboundSendStart: (@MainActor () -> Void)?

    func noteOutboundSendStarted() {
        onOutboundSendStart?()
    }

    /// Pending `hermie_phone` turn grants whose socket dropped mid-turn (e.g. phone locked
    /// right after sending). Re-registered on the reconnected client before `session.resume`
    /// so the bot's waiting phone-tool call succeeds once the user unlocks or taps the push.
    /// Optional iOS hook invoked on sign-out to wipe per-bot `WKWebsiteDataStore` caches for the signed-out gateway.
    /// Returns any profile names whose store removal failed so callers can retain them for retry.
    @ObservationIgnored public var onClearPhoneBrowserData: (@MainActor (_ scopeKey: String, _ profiles: [String]) async -> Set<String>)?
    /// Remembered `DeviceAccess` folder so even an offline sign-out (when `deviceConnections == nil`)
    /// can still discover and wipe persisted phone-browser scopes cleanly.
    @ObservationIgnored public var deviceAccessFolder: URL?

    private struct ResumablePhoneTurn {
        let id: String
        let session: String
        let storedChat: BotChat
        let profile: String
        let target: ChatTarget
        weak var chat: ChatModel?
        let load: Int
        let turnNumber: Int
        let isBrowser: Bool
        let expires: ContinuousClock.Instant
    }
    private var resumablePhoneTurns: [String: [ResumablePhoneTurn]] = [:]

    func preservePhoneTurns(
        _ ids: [String], browserIDs: [String] = [], session: String, storedChat: BotChat, profile: String,
        target: ChatTarget, chat: ChatModel, turnNumber: Int, append: Bool = false
    ) {
        guard (!ids.isEmpty || !browserIDs.isEmpty), phase == .loaded else { return }
        let phoneDeadline = ContinuousClock.now + .seconds(90)
        let browserDeadline = ContinuousClock.now + .seconds(300)
        var fresh = ids.map { id in
            ResumablePhoneTurn(
                id: id, session: session, storedChat: storedChat, profile: profile,
                target: target, chat: chat, load: loadCount, turnNumber: turnNumber,
                isBrowser: false, expires: phoneDeadline
            )
        }
        fresh.append(contentsOf: browserIDs.map { id in
            ResumablePhoneTurn(
                id: id, session: session, storedChat: storedChat, profile: profile,
                target: target, chat: chat, load: loadCount, turnNumber: turnNumber,
                isBrowser: true, expires: browserDeadline
            )
        })
        if append, var existing = resumablePhoneTurns[target.key] {
            let known = Set(existing.map(\.id))
            existing.append(contentsOf: fresh.filter { !known.contains($0.id) })
            resumablePhoneTurns[target.key] = existing
        } else {
            resumablePhoneTurns[target.key] = fresh
        }
        // If a fresh client is already connected (reconnect raced ahead of send's defer), attach now.
        if let current = client, isWatchedClientAlive {
            resumePendingPhoneTurns(on: current, in: loadCount)
        }
    }

    func clearPhoneTurns(for chatKey: String) {
        guard let dropped = resumablePhoneTurns.removeValue(forKey: chatKey) else { return }
        if let current = client {
            for entry in dropped {
                if entry.isBrowser {
                    Task { await current.expirePhoneBrowserTool(entry.id) }
                } else {
                    Task { await current.expirePhoneTool(entry.id) }
                }
            }
        }
    }

    private func pruneResumablePhoneTurns() {
        let now = ContinuousClock.now
        for key in Array(resumablePhoneTurns.keys) {
            let kept = (resumablePhoneTurns[key] ?? []).filter { entry in
                entry.load == loadCount && now < entry.expires &&
                (entry.chat?.matchesPhoneResume(turnNumber: entry.turnNumber, target: entry.target, in: self) ?? false)
            }
            if kept.isEmpty { resumablePhoneTurns.removeValue(forKey: key) }
            else { resumablePhoneTurns[key] = kept }
        }
    }

    func reattachPhoneTurns(on client: GatewayClient, session: String? = nil, profile: String? = nil) async {
        pruneResumablePhoneTurns()
        guard let connections = deviceConnections else { return }
        let entries = resumablePhoneTurns.values.flatMap { $0 }.filter { entry in
            (session == nil || entry.session == session || entry.storedChat.liveID == session) &&
            (profile == nil || entry.profile == profile)
        }
        for entry in entries {
            let load = entry.load, turnNumber = entry.turnNumber, target = entry.target, expires = entry.expires
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak client, weak chat = entry.chat] in
                guard let self, let client, let chat else { return false }
                return self.loadCount == load && self.webClient === client && ContinuousClock.now < expires &&
                    chat.matchesPhoneResume(turnNumber: turnNumber, target: target, in: self)
            }
            if entry.isBrowser {
                if let tool = connections.phoneBrowserTool(id: entry.id, client: client, current: current) {
                    await client.registerPhoneBrowserTool(tool, session: entry.session, profile: entry.profile)
                }
            } else if let tool = connections.tool(id: entry.id, client: client, current: current) {
                await client.registerPhoneTool(tool, session: entry.session, profile: entry.profile)
            }
        }
    }

    private func resumePendingPhoneTurns(on client: GatewayClient, in thisLoad: Int) {
        pruneResumablePhoneTurns()
        let pending = Array(resumablePhoneTurns.values.compactMap(\.first))
        guard !pending.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.reattachPhoneTurns(on: client)
            for entry in pending {
                guard thisLoad == self.loadCount, client === self.client else { return }
                guard let open = try? await client.openChat(entry.storedChat, profile: entry.profile),
                      thisLoad == self.loadCount, client === self.client else { continue }
                self.chatOpened(open, of: entry.target, on: client)
            }
        }
    }

    /// True while any bot chat, regular chat, or group has an outbound send awaiting gateway ack.
    public var hasOutboundSend: Bool {
        chats.values.contains { $0.isSubmitting } || groupState.rooms.values.contains { $0.isSubmitting }
    }

    /// Stable, URL-independent scope key for local caches tied to this gateway installation and account.
    public func gatewayCacheScope() async -> String? {
        guard phase == .loaded, let client = webClient else { return nil }
        guard await client.sessionAuthorityOnceGreeted(), await client.installIsKnown,
              phase == .loaded, webClient === client else { return nil }
        return await client.macAccessKey()
    }

    /// URL-independent scope for navigation-only Live Activity routes across both token and signed-in
    /// accounts (and older gateways without session authority that still report an install ID),
    /// so LAN ↔ Tailscale failover keeps active Live Activities and taps working.
    public func liveWorkScope() async -> String? {
        guard phase == .loaded, let client = webClient else { return nil }
        let install = try? await client.install()
        guard phase == .loaded, webClient === client else { return nil }
        return await client.liveActivityIdentity(knownInstall: install)
    }

    /// Invoked during `signOut()` with the departing gateway's cache scope before disconnecting.
    @ObservationIgnored public var onSignOutCacheScope: (@MainActor (String) -> Void)?

    /// What Pair with iPhone can offer for the gateway in use.
    public enum Pairing: Equatable {
        case code(PairingCode)
        /// The gateway is reached at an address only this Mac can use.
        case onlyThisMac
        /// No gateway, or nothing saved that could be handed on.
        case nothing
    }

    /// The code an iPhone scans to connect to this gateway. The token is read from the
    /// Keychain afresh each time, and is in the code in plain sight (owner, 2026-12-06).
    public func pairing() -> Pairing {
        func offer(_ address: String, _ way: PairingCode.Way) -> Pairing {
            guard let endpoint = GatewayEndpoint(address) else { return .nothing }
            let code = PairingCode(address: endpoint.baseURL.absoluteString, way: way, name: gatewayNickname)
            return code.isLoopbackOnly ? .onlyThisMac : .code(code)
        }
        if let given { return offer(given.address, .token(given.token)) }
        switch store.read() {
        case .gateway(let saved): return offer(saved.address, .token(saved.token))
        case .signedIn(let saved): return offer(saved.address, .password(username: saved.username))
        case .thisMac: return .onlyThisMac
        case .nothing, .unreadable, .locked: return .nothing
        }
    }

    /// Gives the gateway a name of the person's own, kept on the gateway so that every device
    /// shows it. Nothing, or only spaces, goes back to showing its address. One the gateway
    /// cannot be told just now is kept here and told it later; one it will not keep stays here.
    public func nameGateway(_ name: String) {
        guard !gatewayIsFixed, name.trimmingCharacters(in: .whitespacesAndNewlines) != gatewayNickname ?? "" else { return }
        store.setNickname(name, standing: .asked)
        showNickname()
        shareNickname()
        mainNotesSaving?.cancel()
        mainNotesSaving = nil
        saveMainNotes(after: .zero)
    }

    /// The name a Mac's pairing code had for the gateway: its own, unless the gateway has one.
    public func nameGateway(ifUnnamed name: String) {
        guard !gatewayIsFixed, gatewayNickname == nil else { return }
        store.setNickname(name)
        showNickname()
        shareNickname()
        saveMainNotes()
    }

    func showNickname() {
        let name = gatewayIsFixed ? nil : store.nickname
        if name != gatewayNickname { gatewayNickname = name }
    }

    /// The save of the main bot's notes now waiting or under way; see `saveMainNotes`.
    @ObservationIgnored var mainNotesSaving: Task<Void, Never>?
    /// How long after one that did not get through another is tried.
    @ObservationIgnored var mainNotesRetry: Duration = .seconds(60)
    /// The gateway turned out not to keep our notes on the main bot, so it is no longer asked.
    var mainNotesRefused = false
    /// A refusal of a move need not disable saving unrelated preferences.
    var spaceOrderRefused = false
    /// A disconnect's clearing of the Keychain, while it runs.
    var clearing: Task<Void, Never>?
    /// Something the setup screen should say when it opens, such as a token left behind.
    public private(set) var setupNotice: String?
    /// Servers that Hermes's own app on this Mac already connects to, offered at setup.
    private(set) var savedConnections: [SavedHermesConnection] = []
    /// Where those are read from. Nil reads none, as in tests.
    private let hermesConnections: URL?
    /// Hermes's own command on this Mac, found again after an install.
    private var hermesCommand: URL?
    /// How the command is found. Tests inject this so the real one is never in play.
    private let findHermes: () -> URL?
    #if os(macOS)
    /// The installer script to fetch or use. Tests inject a pretend one.
    private let installerScript: URL
    #endif
    /// A test gave the installer outright, so setup may offer install even with the
    /// environment otherwise shut off.
    private let installerWasInjected: Bool
    /// Whether this model reads the process environment at all.
    private let environmentIsRead: Bool
    /// Hermes is running on this Mac and can be connected to with nothing to type.
    public private(set) var thisMacIsRunning = false
    #if os(macOS)
    /// The helper that hands out passes for the connection to Hermes on this Mac.
    private var local: LocalHermes?
    /// The gateway in use is Hermes on this Mac, which has no token.
    /// Also when it is what was saved and could not be reached just now.
    public var isThisMac: Bool { local != nil || (given == nil && store.isThisMac) }
    #else
    public var isThisMac: Bool { given == nil && store.isThisMac }
    #endif

    /// Marks one signed-in session, so that what an old one renews is told from the new.
    private final class SignInMark: Sendable {}

    /// The signed-in session for the gateway in use. It belongs to the gateway and not to
    /// any one connection or load: a refresh token works once, so every connection made
    /// for this gateway shares the one session that holds it.
    private struct SignInInUse {
        let session: SignedInSession
        let mark: SignInMark
        let username: String
        let address: String
        /// What the saved gateway was when this became the one in use. A renewal is saved
        /// only while that still stands.
        let generation: Int
    }
    private var signIn: SignInInUse?
    /// The gateway in use was signed in to with a username and password. Also when that
    /// is what was saved and it could not be reached just now.
    public var isSignedIn: Bool { signIn != nil || (given == nil && store.isSignIn) }
    /// A renewed sign-in could not be saved to the Keychain. The session works until the
    /// app quits; after that the person would have to sign in again.
    public private(set) var signInNotSaved = false

    /// A session kept current for a gateway signed in to. Each renewal is handed to
    /// `keep`, which saves it while this session is still the one in use.
    private func session(for signedIn: SignedIn, username: String, at endpoint: GatewayEndpoint) -> (SignedInSession, SignInMark) {
        let mark = SignInMark()
        let session = SignedInSession(signedIn, at: endpoint) {
            // Asked before every use: where a name leads changes with the network.
            await GatewayProbe.mayCarryToken(to: endpoint)
        } renewed: { [weak self] new in
            await self?.keep(new, for: mark)
        }
        return (session, mark)
    }

    /// Saves a renewed session, unless the gateway has been left since. The check is made
    /// again where the saving is done, one change at a time, so a renewal can never undo
    /// a disconnect or overwrite the gateway connected to after it.
    private func keep(_ new: SignedIn, for mark: SignInMark) async {
        #if os(iOS)
        if signIn?.mark === mark { shareRevision &+= 1 }
        #endif
        for attempt in 0..<3 {
            guard let signIn, signIn.mark === mark else { return }
            // What it holds now: a later renewal may have overtaken this one.
            let latest = attempt == 0 ? new : await signIn.session.latest
            let saving = SavedSignIn(address: signIn.address, provider: latest.provider, username: signIn.username, refreshToken: latest.refreshToken)
            do {
                _ = try await keeper.keep(saving, for: signIn.generation)
                if self.signIn?.mark === mark { signInNotSaved = false }
                return
            } catch {
                // The Keychain refused. Tried again shortly, and said if it goes on refusing.
                if self.signIn?.mark === mark { signInNotSaved = true }
                // Not after the last try: there is nothing left to wait for.
                if attempt < 2 { try? await Task.sleep(for: .seconds(2)) }
            }
        }
    }

    /// Connects to a gateway signed in to at an earlier launch, or again after the line
    /// dropped. The session is made once and shared: only the first use renews it.
    /// `generation` is the count of changes read together with `saved`.
    private func makeSignedInClient(_ saved: SavedSignIn, generation: Int, for thisLoad: Int) async throws -> GatewayClient {
        guard let endpoint = GatewayEndpoint(saved.address) else { throw GatewayProblem.BadAddress() }
        gatewayAddress = endpoint.label
        switch await GatewayProbe.trust(of: endpoint) {
        case .trusted: break
        case .unresolved: throw GatewayError.notConnected
        case .notPrivate: throw GatewayProblem.NoLongerPrivate()
        }
        guard thisLoad == loadCount else { throw CancellationError() }
        // Nothing is awaited between looking for the session and making it, so two loads
        // can never each make one from the same saved token.
        let session: SignedInSession
        if let signIn, signIn.address == saved.address, signIn.username == saved.username, signIn.generation == generation {
            session = signIn.session
        } else {
            // Nothing that opens the gateway is held yet: the first use renews it.
            let stale = SignedIn(accessToken: "", refreshToken: saved.refreshToken, expiresAt: .distantPast, provider: saved.provider, userID: saved.username)
            let (made, mark) = self.session(for: stale, username: saved.username, at: endpoint)
            signIn = SignInInUse(session: made, mark: mark, username: saved.username, address: saved.address, generation: generation)
            session = made
        }
        let client = GatewayClient(endpoint: endpoint, credential: .signedIn(session))
        await client.connect()
        guard thisLoad == loadCount else {
            await client.disconnect()
            throw CancellationError()
        }
        self.client = client
        watch(client, in: thisLoad)
        return client
    }

    /// Signs in to a gateway with a username and password, and connects. The password is kept
    /// in iCloud Keychain, where the app may, and otherwise nowhere. `taking` is for one from there.
    public func signIn(to found: GatewayProbe.Found, username: String, password: String, taking: TakingUp? = nil) async -> SetUpFailure? {
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty, !password.isEmpty else { return SetUpFailure(text: "Enter your username and password.") }
        guard let provider = found.passwordProvider else { return SetUpFailure(text: "This server doesn't sign in with a password.") }
        let endpoint = found.endpoint
        let notPrivate = SetUpFailure(text: GatewayClient.notPrivate)
        // Asked at the moment of sending, as for a token.
        switch await GatewayProbe.trust(of: endpoint) {
        case .trusted: break
        case .unresolved: return SetUpFailure(text: "Hermes isn't answering.")
        case .notPrivate: return notPrivate
        }
        let signedIn: SignedIn
        do {
            signedIn = try await GatewaySignIn.signIn(at: endpoint, provider: provider, username: username, password: password) {
                await GatewayProbe.mayCarryToken(to: endpoint)
            }
        } catch GatewaySignIn.Failure.notPrivate {
            return notPrivate
        } catch GatewaySignIn.Failure.wrongPassword {
            return SetUpFailure(text: "That username or password wasn't accepted.", tokenRefused: true)
        } catch GatewaySignIn.Failure.tooManyTries {
            return SetUpFailure(text: "Too many tries. Wait a moment, then try again.")
        } catch GatewaySignIn.Failure.unreachable {
            return SetUpFailure(text: "Hermes isn't answering.")
        } catch {
            return SetUpFailure(text: "The gateway answered in a way this app doesn't understand.")
        }
        let (session, mark) = session(for: signedIn, username: username, at: endpoint)
        let trial = GatewayClient(endpoint: endpoint, credential: .signedIn(session))
        await trial.connect()
        let bots: [Bot]
        do {
            bots = try await trial.listBots()
        } catch {
            await trial.disconnect()
            // Signed in a moment ago and turned away all the same.
            if case GatewayError.unauthorized = error { return SetUpFailure(text: "Signed in, but the gateway then turned the app away. Try again.") }
            return SetUpFailure(text: GatewayProblem.text(for: error))
        }
        let address = endpoint.baseURL.absoluteString
        // What the session holds now, not what signing in gave: connecting may already
        // have renewed it, and the token it was given first no longer works then.
        let held = await session.latest
        let generation: Int
        do {
            await clearing?.value
            if isCalledOff(taking) { return await disconnected(trial) }
            generation = try await keeper.save(
                SavedSignIn(address: address, provider: held.provider, username: username, refreshToken: held.refreshToken),
                password: password, taking: taking?.generation)
        } catch let why as SavedGatewayKeeper.CalledOff {
            return await disconnected(trial, saying: why)
        } catch {
            await trial.disconnect()
            return SetUpFailure(text: "Couldn't save the sign-in to the Keychain.")
        }
        if isCalledOff(taking) { return await disconnected(trial) }
        let old = forgetConnection()
        becameTheOneInUse()
        signIn = SignInInUse(session: session, mark: mark, username: username, address: address, generation: generation)
        client = trial
        gatewayAddress = endpoint.label
        beginProviderQuestion(load: loadCount)
        take(bots)
        selectedID = bots.first?.id
        setupNotice = nil
        phase = .loaded
        markConnectionReady(trial)
        watch(trial, in: loadCount)
        await onGatewayConnected(client: trial, load: loadCount)
        // Renewed while it was being saved and adopted: that renewal had nowhere to go.
        let now = await session.latest
        if now.refreshToken != held.refreshToken { await keep(now, for: mark) }
        await old?.disconnect()
        return nil
    }

    /// What went wrong, in words. On this Mac there is no token to have been refused, and
    /// a sign-in that has ended is said to be that.
    public func text(for error: any Error) -> String {
        if case GatewayError.unauthorized = error, isSignedIn { return signInEnded }
        if case GatewayError.unauthorized = error, isThisMac { return GatewayProblem.thisMacRefused }
        return GatewayProblem.text(for: error)
    }
    private var lookingAtThisMac: Task<Void, Never>?
    #if os(macOS)
    /// Helpers of connections to this Mac still being made. Ended when the gateway is
    /// forgotten, so none of them goes on to open a socket after that.
    private var pendingLocals: [LocalHermes] = []
    #endif

    /// Runs once a connection to this Mac is proven and before it is saved. For tests.
    var beforeSavingThisMac: (() async -> Void)?
    /// Runs each time a read of the bots is published. For tests.
    var botsPublishedForTests: (@MainActor () -> Void)?

    #if os(macOS)
    private func noLongerPending(_ helper: LocalHermes) {
        pendingLocals.removeAll { $0 === helper }
    }
    #endif

    /// What setup offers with nothing to type: Hermes on this Mac, then the servers
    /// Hermes's own app has saved.
    public struct SetupOffer: Identifiable, Equatable {
        public enum Kind: Equatable {
            /// One the person's other devices connect to, from iCloud Keychain.
            case synced(SyncedGateway)
            case thisMac
            case saved(SavedHermesConnection)
            case install
        }
        public let kind: Kind
        public let detail: String
        /// The server this is, where it is one from iCloud Keychain.
        public var synced: SyncedGateway? {
            if case .synced(let server) = kind { return server }
            return nil
        }
        public var id: String {
            switch kind {
            case .synced(let synced): "synced-\(synced.installID ?? synced.id)"
            // No server Hermes's app saves can have this id: theirs are never empty.
            case .thisMac: ""
            case .saved(let saved): "saved-\(saved.id)"
            case .install: "install"
            }
        }
        public var label: String {
            switch kind {
            case .synced(let synced): synced.label
            case .thisMac: "This Mac"
            case .saved(let saved): saved.label
            case .install: "Install Hermes"
            }
        }
    }

    public var setupOffers: [SetupOffer] {
        let local = hermesCommand.map { _ in
            SetupOffer(kind: .thisMac, detail: thisMacIsRunning ? "Hermes is running here" : "Hermes is installed here")
        }
        let synced = syncedOffers.map { SetupOffer(kind: .synced($0.gateway), detail: $0.detail) }
        let saved = savedConnections.filter { saved in
            // The same server, already offered by the name the person gave it here.
            !syncedOffers.contains { $0.addresses.contains { GatewayEndpoint($0) == saved.endpoint } }
        }.map {
            SetupOffer(kind: .saved($0), detail: "\($0.endpoint?.label ?? $0.address) · Saved in Hermes")
        }
        let install = canInstallHermes && !(saved + synced).isEmpty ? [SetupOffer(kind: .install, detail: "On this Mac")] : []
        return synced + (local.map { [$0] } ?? []) + saved + install
    }
    /// State for the separate regular Chats mode.
    public let regularState: RegularChatsState
    /// Group chats, shown in Bots.
    public let groupState = GroupsState()
    /// Where every change to the saved gateway is made, one at a time.
    let keeper: SavedGatewayKeeper
    /// The gateway was given outright, so it can't be changed from inside the app.
    public var gatewayIsFixed: Bool { given != nil }

    public init(
        gateway: (address: String, token: String)? = nil, store: GatewayStore? = nil, readsEnvironment: Bool = true,
        hermesConnections: URL? = nil, hermesCommand: URL? = nil, findHermes: (() -> URL?)? = nil,
        installerScript: URL? = nil, alerts: WaitingAlerts = .silent(),
        modeDefaults: UserDefaults? = nil, synced: SyncedGatewayStore? = nil
    ) {
        self.alerts = alerts
        // What the launch environment may name for development (HERMES_URL, HERMES_BOT_STORE
        // and the rest below). A phone's release build takes none of it.
        #if DEBUG || os(macOS)
        let development = readsEnvironment
        #else
        let development = false
        #endif
        // HERMES_BOT_HERMES names another command to ask, for trying "This Mac" during
        // development with a pretend one.
        let namedCommand = development ? ProcessInfo.processInfo.environment["HERMES_BOT_HERMES"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } : nil
        self.environmentIsRead = readsEnvironment
        let found = findHermes ?? {
            // A command named for development is authoritative even while absent: never
            // fall back to the real one behind it. This is how install is tried safely.
            if let namedCommand {
                return FileManager.default.isExecutableFile(atPath: namedCommand.path) ? namedCommand : nil
            }
            #if os(macOS)
            return readsEnvironment && gateway == nil ? LocalHermes.findCommand() : nil
            #else
            return nil
            #endif
        }
        self.findHermes = found
        self.hermesCommand = hermesCommand ?? found()
        self.installerWasInjected = installerScript != nil
        let namedInstaller = development ? ProcessInfo.processInfo.environment["HERMES_BOT_INSTALLER"].flatMap { text in
            text.isEmpty ? nil : (text.contains("://") ? URL(string: text) : URL(fileURLWithPath: text))
        } : nil
        #if os(macOS)
        self.installerScript = installerScript ?? namedInstaller ?? HermesInstaller.officialScript
        #endif
        // Only the app proper looks at Hermes's own app's file; a test names one, or none.
        // HERMES_BOT_CONNECTIONS names another file to read them from, for trying setup
        // during development without showing the real ones.
        let named = development ? ProcessInfo.processInfo.environment["HERMES_BOT_CONNECTIONS"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } : nil
        #if os(macOS)
        self.hermesConnections = hermesConnections ?? named ?? (readsEnvironment && gateway == nil ? HermesDesktopConnections.file : nil)
        #else
        self.hermesConnections = hermesConnections ?? named
        #endif
        let environment = development ? ProcessInfo.processInfo.environment : [:]
        /// Set and not blank: an empty variable is the same as none.
        func value(_ name: String) -> String? {
            environment[name].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        if let gateway {
            given = SavedGateway(address: gateway.address, token: gateway.token)
        } else if let address = value("HERMES_URL"), let token = value("HERMES_TOKEN") {
            given = SavedGateway(address: address, token: token)
        } else {
            given = nil
        }
        let trialStoreName = value("HERMES_BOT_STORE")
        let resolvedModeDefaults: UserDefaults? = modeDefaults ?? (
            readsEnvironment && gateway == nil
                ? (trialStoreName.flatMap { UserDefaults(suiteName: "HermesBot.trial.\($0)") } ?? .standard)
                : nil
        )
        self.regularState = RegularChatsState(modeDefaults: resolvedModeDefaults)
        // HERMES_BOT_STORE names a separate place to save a gateway, so trying setup during
        // development leaves the real saved gateway alone.
        // Its preferences and Keychain items go under names that can never be the real store's.
        self.store = store
            ?? trialStoreName.map {
                GatewayStore(suite: "HermesBot.trial.\($0)", service: "HermesBot trial store \($0)")
            }
            ?? GatewayStore()
        // A gateway given outright is nothing of the person's to keep.
        self.synced = given == nil ? synced : nil
        keeper = SavedGatewayKeeper(store: self.store, synced: self.synced)
        landLate = self.store.picturesMayLandLate
        files.totalCostLimit = 120_000_000
        gatewayNickname = given == nil ? self.store.nickname : nil
        // Known without waiting: with nothing given and no address saved, open on setup.
        if given == nil, !self.store.hasGateway {
            // Unless another of the person's devices may have left one for it to take up.
            if keepsSynced, !self.store.leftSynced {
                isTakingSynced = true
            } else {
                phase = .needsSetup
                findSavedConnections()
            }
        }
        self.alerts.onSelectBot = { [weak self] id in self?.openFromNotification(id) }
        groupState.notesChanged = { [weak self] in self?.saveMainNotes() }
    }

    private func openFromNotification(_ id: String) {
        if let groupID = Self.groupID(fromKey: id) {
            if let group = groups.first(where: { $0.id == groupID }) {
                show(group)
                notificationOpens += 1
            }
            return
        }
        if let chatID = ChatTarget.regularSessionID(fromKey: id) {
            if regularState.chats.contains(where: { $0.id == chatID && !regularState.deletingIDs.contains($0.id) }) {
                pendingNotificationBotID = nil
                appMode = .chats
                chatSelection = .chat(chatID)
                notificationOpens += 1
            } else if regularState.chats.isEmpty {
                pendingNotificationBotID = id
            }
            return
        }
        if bots.contains(where: { $0.id == id && !deleting.contains($0.id) }) {
            pendingNotificationBotID = nil
            appMode = .bots
            selectedID = id
            notificationOpens += 1
        } else if bots.isEmpty {
            pendingNotificationBotID = id
        }
    }

    func retryPendingRegularNotification() {
        guard let pending = pendingNotificationBotID,
              ChatTarget.regularSessionID(fromKey: pending) != nil else { return }
        openFromNotification(pending)
    }

    /// Reads what Hermes's own app on this Mac connects to, for setup to offer.
    public func findSavedConnections() {
        savedConnections = hermesConnections.map { HermesDesktopConnections.read(from: $0) } ?? []
        lookAtThisMac()
    }

    /// Asks Hermes's command whether a gateway is running on this Mac. Nothing is started
    /// and nothing is kept: the helper is ended as soon as it has answered.
    private func lookAtThisMac() {
        #if os(macOS)
        guard let hermesCommand, lookingAtThisMac == nil else { return }
        lookingAtThisMac = Task { [weak self] in
            let helper = LocalHermes(command: hermesCommand)
            let isRunning = (try? await helper.endpoint()) != nil
            await helper.stop()
            guard let self else { return }
            self.lookingAtThisMac = nil
            if self.thisMacIsRunning != isRunning { self.thisMacIsRunning = isRunning }
        }
        #endif
    }

    /// Waits for the look at this Mac that is under way, if one is. For tests.
    func settleThisMac() async {
        await lookingAtThisMac?.value
    }

    /// Whether setup can offer to put Hermes on this Mac: none is here, no gateway was
    /// fixed from outside, and the environment (or a test's pretend installer) may be used.
    public var canInstallHermes: Bool {
        hermesCommand == nil && given == nil && (environmentIsRead || installerWasInjected)
    }

    public enum InstallState: Equatable {
        case idle
        case running(title: String, index: Int, count: Int, detail: String?)
        case failed(stage: String, reason: String, lastLine: String)
    }
    public private(set) var installState: InstallState = .idle
    #if os(macOS)
    private var activeInstaller: HermesInstaller?
    #endif
    private var gatewayEnsuring: Task<Bool, Never>?
    private var installAttempt = 0
    private var installSettled = true
    /// The install under way is ended when the app ends.
    private var terminationObserved = false

    #if os(macOS)
    final class InstallProgress: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: HermesInstaller.Progress?
        private var sequence = 0
        private var applied = 0
        var value: HermesInstaller.Progress? { lock.withLock { stored } }
        func take(_ progress: HermesInstaller.Progress) -> Int {
            lock.withLock {
                stored = progress
                sequence += 1
                return sequence
            }
        }
        func apply(_ number: Int) -> Bool {
            lock.withLock {
                guard number > applied else { return false }
                applied = number
                return true
            }
        }
        func close() {
            lock.withLock { applied = Int.max }
        }
    }

    /// Installs Hermes with its own installer, starts its gateway and connects to it.
    public func installHermes() async {
        if case .running = installState { return }
        observeTermination()
        installAttempt += 1
        let attempt = installAttempt
        installSettled = false
        installState = .running(title: "Getting the installer", index: 0, count: 0, detail: nil)
        let installer = HermesInstaller(script: installerScript)
        activeInstaller = installer
        let latest = InstallProgress()
        func settle(_ state: InstallState) -> Bool {
            guard installAttempt == attempt, !installSettled else { return false }
            installSettled = true
            installState = state
            activeInstaller = nil
            return true
        }
        do {
            try await installer.install(extraSteps: 1) { [weak self] progress in
                let number = latest.take(progress)
                Task { @MainActor [weak self] in
                    guard let self,
                          self.installAttempt == attempt,
                          !self.installSettled,
                          latest.apply(number)
                    else { return }
                    self.installState = .running(title: progress.title, index: progress.index, count: progress.count, detail: progress.detail)
                }
            }
            latest.close()
            let count = latest.value?.count ?? 1
            guard installAttempt == attempt, !installSettled else { return }
            installState = .running(title: "Starting Hermes", index: count, count: count, detail: nil)
            hermesCommand = findHermes()
            guard hermesCommand != nil else {
                _ = settle(.failed(stage: "Starting Hermes", reason: "Hermes was installed but did not start.", lastLine: ""))
                return
            }
            guard installAttempt == attempt, !installSettled else { return }
            if let failure = await connectToThisMac(cancelled: { self.installSettled || self.installAttempt != attempt }) {
                guard installAttempt == attempt, !installSettled else { return }
                _ = settle(.failed(stage: "Starting Hermes", reason: failure.text, lastLine: ""))
            } else {
                await applyFreshMacBrowserDefault()
                _ = settle(.idle)
            }
        } catch HermesInstaller.Failure.cancelled {
            _ = settle(.idle)
        } catch HermesInstaller.Failure.download(let message) {
            _ = settle(.failed(stage: "Getting the installer", reason: message, lastLine: ""))
        } catch HermesInstaller.Failure.manifest {
            _ = settle(.failed(stage: "Getting the installer", reason: "The installer could not be understood.", lastLine: ""))
        } catch HermesInstaller.Failure.stage(let title, let reason, let lastLine) {
            _ = settle(.failed(stage: title, reason: reason, lastLine: lastLine))
        } catch {
            _ = settle(.failed(stage: "Install Hermes", reason: error.localizedDescription, lastLine: ""))
        }
    }

    /// Cancels the install attempt now running, including the gateway-starting step.
    public func cancelInstall() {
        guard case .running = installState, !installSettled else { return }
        installSettled = true
        installState = .idle
        let installer = activeInstaller
        activeInstaller = nil
        gatewayEnsuring?.cancel()
        Task { await installer?.cancel() }
    }
    #endif

    /// Lets the connect-to-a-server link leave a failure behind.
    public func leaveInstall() {
        installState = .idle
    }

    private func observeTermination() {
        guard !terminationObserved else { return }
        terminationObserved = true
        #if os(macOS)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            HermesInstaller.terminateAllForQuit()
            LocalHermes.terminateEnsuresForQuit()
        }
        #endif
    }
    /// Counts loads, so one that was overtaken by a newer one leaves the newer one's work alone.
    public var loadCount = 0

    public var selected: Bot? { bots.first { $0.id == selectedID } }
    public var mainBot: Bot? { bots.first(where: \.isDefault) }
    /// The bots below the main one: those pinned first, each group in the gateway's order.
    public var otherBots: [Bot] { Self.others(of: bots, pinned: { self.isPinned($0) }) }

    static func others(of bots: [Bot], pinned: (Bot) -> Bool) -> [Bot] {
        let others = bots.filter { !$0.isDefault }
        return others.filter(pinned) + others.filter { !pinned($0) }
    }

    /// Pinned, as asked here and not yet saved, or as the gateway holds it.
    public func isPinned(_ bot: Bot) -> Bool { pinning[bot.id]?.value ?? bot.isPinned }

    /// Something asked from a row's menu and not yet answered, shown meanwhile. Each ask has
    /// a number of its own, so the answer to an earlier one never clears a later one that
    /// asked the same.
    private struct Asked<Value> {
        let value: Value
        let number: Int
    }
    private var asks = 0
    private func ask<Value>(_ value: Value) -> Asked<Value> {
        asks += 1
        return Asked(value: value, number: asks)
    }
    private var pinning: [Bot.ID: Asked<Bool>] = [:]
    /// A mark put on (when) or taken off (nil).
    private var marking: [Bot.ID: Asked<Date?>] = [:]
    /// How far Mark as Read read a chat, until the gateway has it. Kept apart from how far
    /// it was read by looking, so a Mark as Read that does not stay gives the dot back.
    private var readAsked: [Bot.ID: Asked<Date>] = [:]
    /// When the person last turned to each bot's chat, or came back to the app with it
    /// showing. A mark made before then has been looked past, wherever it was made.
    private var turnedTo: [Bot.ID: Date] = [:]
    /// Marks looked past that the gateway would not take off: not asked again.
    private var unclearable: [Bot.ID: Date] = [:]

    /// When the person marked a bot unread (here or on another device), as asked or as held.
    private func markedAt(_ bot: Bot) -> Date? {
        if let asked = marking[bot.id] { return asked.value }
        return bot.markedUnread
    }

    /// The bots in the order the roster shows them, the main bot first, less any being
    /// deleted: what the keyboard goes through.
    public var order: [Bot.ID] {
        ((mainBot.map { [$0] } ?? []) + otherBots).map(\.id).filter { !deleting.contains($0) }
    }

    /// The bots viewed, for ⌘[ and ⌘].
    private var history = BotHistory()
    /// The selection is being moved by going back or forward, which is not a visit.
    private var isGoingThroughHistory = false

    func goBack() {
        guard let id = history.goBack(from: selectedID, among: Set(order)) else { return }
        isGoingThroughHistory = true
        selectedID = id
        isGoingThroughHistory = false
    }

    func goForward() {
        guard let id = history.goForward(from: selectedID, among: Set(order)) else { return }
        isGoingThroughHistory = true
        selectedID = id
        isGoingThroughHistory = false
    }

    public func look(for bot: Bot) -> AvatarLook {
        looks[bot.id] ?? bot.look
    }

    /// One chat per target (bot id or `"chat:<sessionID>"`), kept while the app runs, so a
    /// bot or regular chat goes on answering when another is selected.
    var chats: [String: ChatModel] = [:]

    public func chat(for bot: Bot) -> ChatModel { chat(for: ChatTarget(bot)) }

    public func chat(for target: ChatTarget) -> ChatModel {
        if let existing = chats[target.key] { return existing }
        let created = newChat(for: target)
        chats[target.key] = created
        return created
    }

    /// A chat for a bot or regular session, sharing the gateway's memory of connection cards.
    func newChat(for target: ChatTarget) -> ChatModel {
        let chat = ChatModel()
        chat.questions.memory = connectionMemory
        chat.questions.owner = target.key
        chat.approvalsHold = approvalsHold
        chat.questions.onChange = { [weak self] in self?.waitingChanged() }
        return chat
    }

    private func newChat(for bot: Bot) -> ChatModel {
        newChat(for: ChatTarget(bot))
    }

    /// Whose a connection card heard of in a chat is: the bot whose chat it is, once claimed,
    /// or the chat itself until then.
    private func memoryKey(_ opID: String, inSession session: String?) -> ConnectionMemory.Key {
        if let session, let owner = liveSessions[session] { return .init(owner: owner.bot, op: opID) }
        return .chat(session ?? "", op: opID)
    }

    private func take(_ bots: [Bot], previous: [Bot.ID: Bot] = [:], recovering: Bool = false) {
        let previousNames = Set(self.bots.map(\.name))
        let newNames = Set(bots.map(\.name))
        self.bots = bots
        mainNotesRead()
        botsPublishedForTests?()
        if newNames != previousNames {
            approvalsStateChanged(because: "The bots on the gateway changed since this was read.")
        } else {
            invalidateApprovalsIfRosterChanged(to: newNames)
        }
        looks = Dictionary(bots.map { ($0.id, $0.look) }, uniquingKeysWith: { first, _ in first })
        let existing = previews
        previews = Dictionary(bots.compactMap { bot in
            guard let chat = bot.chat else { return nil }
            if previous[bot.id]?.chat?.preview == chat.preview, let formatted = existing[bot.id] {
                return (bot.id, formatted)
            }
            // Hermes's notice of background work is the newest row while the bot answers it.
            // What another bot said to it reads as that bot's, without Hermes's signature.
            let text = BackgroundNotice.preview(chat.preview)
                ?? ReplyFormat.preview(of: BotMessage.preview(chat.preview) ?? ChatRequest.preview(chat.preview))
            return (bot.id, text)
        }, uniquingKeysWith: { first, _ in first })
        for bot in bots where chats[bot.id] == nil { chats[bot.id] = newChat(for: bot) }
        if let pending = pendingNotificationBotID, !bots.isEmpty, ChatTarget.regularSessionID(fromKey: pending) == nil {
            pendingNotificationBotID = nil
            if bots.contains(where: { $0.id == pending && !deleting.contains($0.id) }) {
                // As when it is clicked with the roster loaded: Bots, and that bot.
                appMode = .bots
                selectedID = pending
                notificationOpens += 1
            }
        }
        refreshUnread()
        waitingChanged()
        catchUpShowing(recovering: recovering)
    }

    /// How far each chat's history has been put on screen: the time of the chat as the
    /// roster had it when its messages were last read in. The distant past for one read in
    /// with nothing said.
    private struct ShownChatMark: Equatable {
        let liveID: String?
        let lastActive: Date
        let messageCount: Int
        let preview: String

        init(_ chat: BotChat?) {
            liveID = chat?.liveID
            lastActive = chat?.lastActive ?? .distantPast
            messageCount = chat?.messageCount ?? 0
            preview = chat?.preview ?? ""
        }
    }

    private var shownThrough: [Bot.ID: Date] = [:]
    private var shownMarks: [Bot.ID: ShownChatMark] = [:]

    /// A chat's messages have been read in and are on screen, as far as this copy of the bot
    /// knew of. Told by the chat itself, only when they really were.
    func didShow(_ bot: Bot) {
        shownThrough[bot.id] = bot.chat?.lastActive ?? .distantPast
        shownMarks[bot.id] = ShownChatMark(bot.chat)
        // A chat put on screen: anything its bot is waiting on the person for is shown with it.
        if bot.id == selectedID { lookForQuestions(of: [bot]) }
        // More may have been said while that was being read in; if so it is read in too.
        // And the chat now on screen in front of the person carries no dot.
        if bot.id == selectedID {
            refreshUnread()
            catchUpShowing()
        }
    }

    /// Brings the chat that is showing up to date when something was said in it that is not
    /// on screen (by a routine, or from another device), and counts as read what is.
    private func catchUpShowing(recovering: Bool = false, force: Bool = false) {
        // One whose history has been read in once: the first reading is the view's own.
        guard appMode == .bots else { return }
        if let bot = selected, let chat = chats[bot.id], !chat.isWorking {
            let current = ShownChatMark(bot.chat)
            let changed = shownMarks[bot.id].map { $0 != current } == true
            let failed = if case .failed = chat.phase { true } else { false }
            if changed || (force && shownMarks[bot.id] != nil) || (recovering && (failed || chat.sendProblem != nil)) {
                Task { await chat.load(bot, from: self) }
            }
        }
        readSelected()
    }

    public func isWorking(_ bot: Bot) -> Bool { chats[bot.id]?.isWorking ?? false }
    /// What a bot is up to, for its face wherever it is shown: the chat's own, so they match.
    public func work(of bot: Bot) -> FaceWork? { chats[bot.id]?.work }

    /// The connection, for sending. One that has dropped is made afresh, so a gateway that
    /// was out of reach for a moment can be sent to again without restarting the app.
    func liveClient() async throws -> GatewayClient {
        guard client != nil else { throw GatewayError.notConnected }
        let client = try await connectedClient(for: loadCount)
        // Before any chat is opened on it, so the bots' questions there come to this app.
        await client.answerQuestions()
        return client
    }

    /// Which bot or regular chat each open session belongs to, by its target key, with the
    /// connection it was opened on.
    var liveSessions: [String: (bot: String, client: GatewayClient)] = [:]
    /// Questions for an open chat that the roster had not yet been told of, until it is.
    private var unclaimed: [String: [(question: BotQuestion, client: GatewayClient)]] = [:]
    /// Questions the gateway has said are over, lately, on the connection in use: one that
    /// ends while its chat is being opened must not be put up from the opening's snapshot.
    private var endedLately: [EndedQuestion] = []

    /// The newest word the gateway has sent on each open connection card, by operation, on the
    /// connection in use: a card still waiting for its chat to be claimed, or coming back in an
    /// opening's snapshot, is shown as that word says, not as it was first asked.
    private var connectionUpdates: [String: (update: ConnectionRequest, session: String?, client: GatewayClient, order: Int)] = [:]
    private var connectionUpdatesHeard = 0
    /// What is kept for each connection card on this gateway while it may still be answered
    /// (`ConnectionMemory`): one for the gateway, handed to every chat, cleared when it is left.
    let connectionMemory = ConnectionMemory()
    /// Chats not yet claimed here whose turn ended lately, and when. A connection card holds
    /// its turn until it settles, so one in an opening's snapshot taken before that end may be
    /// over, and is checked with the gateway; a card asked after it comes as its own request.
    private var turnsEndedUnclaimed: [String: Date] = [:]
    /// Questions held back from a chat's opening until it is looked at again (#46), by live
    /// session id. The one record of them: every turn end reaches it (`turnEnded`), so a
    /// request it makes obsolete is never put up by the look or its fallback (Codex on PR 59).
    private var heldForRecheck: [String: [(question: BotQuestion, client: GatewayClient)]] = [:]

    /// A question the gateway said was over, by its id and, where the gateway named it, its chat.
    private struct EndedQuestion: Equatable {
        let id: String
        let session: String?

        func names(_ question: BotQuestion) -> Bool {
            id == question.id && (session?.isEmpty != false || session == question.sessionID)
        }
    }
    /// How long a question waits for its chat to be claimed before the gateway is told it
    /// cannot be shown here.
    var unclaimedWait: Duration = .seconds(10)

    /// A bot's chat has been opened on a connection: questions in it go to that bot's chat,
    /// starting with those it was already waiting on.
    func chatOpened(_ open: LiveChat, of bot: Bot, on client: GatewayClient) {
        guard let chat = chats[bot.id] else { return }
        claim(open, for: bot.id, profile: bot.name, in: chat, on: client) { [weak self] in
            self?.bots.first(where: { $0.id == bot.id })?.chat ?? bot.chat
        }
    }

    /// A chat has been opened on a connection, a bot's or a regular one, known here by `key`:
    /// questions in it go to that chat, starting with those it was already waiting on.
    /// `stored` gives the stored chat to look at again, as it is now.
    func claim(_ open: LiveChat, for key: String, profile: String, in chat: ChatModel, on client: GatewayClient,
               stored: @escaping @MainActor () -> BotChat?) {
        guard client === self.client, client !== watchedClient || isWatchedClientAlive else { return }
        // One open chat per target on a connection: one it had before, under another live id,
        // has been let go of, and must not keep the look for waiting chats from this one.
        liveSessions = liveSessions.filter { $0.key == open.sessionID || $0.value.bot != key || $0.value.client !== client }
        liveSessions[open.sessionID] = (key, client)
        // What was kept for cards heard in this chat before it was claimed is its owner's now.
        connectionMemory.adopt(session: open.sessionID,
                               ops: Set(open.waiting.map(\.id) + (unclaimed[open.sessionID] ?? []).map(\.question.id)), bot: key)
        // Kept for its 30 s, not used up by the first opening: every opening of this chat
        // in that time may carry a snapshot from before the end (#46).
        let turnEnded = turnsEndedUnclaimed[open.sessionID].map { Date.now.timeIntervalSince($0) < 30 } ?? false
        if !turnEnded { turnsEndedUnclaimed[open.sessionID] = nil }
        // A turn ended while this chat was opening, so the snapshot may be from before it and
        // hold a question another app has since answered. Such questions are put up only if a
        // fresh look at the chat, taken after that end was heard, still holds them (#46).
        let recheck = turnEnded ? stored() : nil
        var toRecheck: [BotQuestion] = []
        for question in open.waiting where !endedLately.contains(where: { $0.names(question) }) {
            if recheck != nil, !{ if case .connection = question.kind { true } else { false } }() {
                toRecheck.append(question)
                continue
            }
            put(question, in: chat, on: client)
            // A turn ended while this chat was opening, and this card was not known to be its:
            // the gateway says whether it is still open, and one that is not is over here too.
            if turnEnded, case .connection = question.kind {
                let opID = question.id
                Task { [weak self] in
                    guard let open = try? await client.connectionIsOpen(opID, inSession: question.sessionID, profile: profile), !open,
                          let self, client === self.client else { return }
                    self.chats[key]?.questions.connectionGone(opID, on: client)
                }
            }
        }
        for waiting in unclaimed.removeValue(forKey: open.sessionID) ?? []
        where waiting.client === client && !endedLately.contains(where: { $0.names(waiting.question) }) {
            put(waiting.question, in: chat, on: client)
        }
        if let recheck, !toRecheck.isEmpty {
            var held = heldForRecheck[open.sessionID] ?? []
            for question in toRecheck where !held.contains(where: { $0.question.id == question.id && $0.client === client }) {
                held.append((question, client))
            }
            heldForRecheck[open.sessionID] = held
            let ids = Set(toRecheck.map(\.id))
            let thisLoad = loadCount
            Task { [weak self] in
                await self?.recheck(ids, from: open, chat: recheck, for: key, profile: profile, on: client, in: thisLoad, stored: stored)
            }
        }
    }

    /// Opens a chat again to see which of the questions held back from its opening are still
    /// asked, puts those up, and ends any of the others shown meanwhile by another way. Tried
    /// twice; if the gateway cannot be asked at all they are put up, since a question lost is
    /// worse than one already answered elsewhere (whose answer the gateway drops).
    private func recheck(_ ids: Set<String>, from open: LiveChat, chat stored: BotChat, for key: String, profile: String,
                         on client: GatewayClient, in thisLoad: Int, stored again: @escaping @MainActor () -> BotChat?) async {
        var fresh: LiveChat?
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            guard thisLoad == loadCount, client === self.client else { return }
            if let opened = try? await client.openChat(stored, profile: profile) {
                fresh = opened
                break
            }
        }
        guard thisLoad == loadCount, client === self.client else { return }
        // What is still held of this look's questions: a turn end meanwhile has let go of any
        // request it made obsolete.
        let session = open.sessionID
        let left = heldForRecheck[session] ?? []
        let held = left.filter { ids.contains($0.question.id) && $0.client === client }.map(\.question)
        let rest = left.filter { !(ids.contains($0.question.id) && $0.client === client) }
        heldForRecheck[session] = rest.isEmpty ? nil : rest
        guard let chat = chats[key], liveSessions[session]?.bot == key else { return }
        guard let fresh else {
            for question in held where !endedLately.contains(where: { $0.names(question) }) { put(question, in: chat, on: client) }
            return
        }
        // Opened again under another live id: taken up as any opening is.
        guard fresh.sessionID == open.sessionID else {
            return claim(fresh, for: key, profile: profile, in: chat, on: client, stored: again)
        }
        let still = Set(fresh.waiting.map(\.id))
        for question in fresh.waiting where held.contains(where: { $0.id == question.id }) && !endedLately.contains(where: { $0.names(question) }) {
            put(question, in: chat, on: client)
        }
        for question in held where !still.contains(question.id) {
            chat.questions.ended(question.id, inSession: open.sessionID, on: client, reason: nil)
        }
    }

    /// A turn has ended in a chat. Questions open in it that only the turn kept open are over;
    /// for a chat not yet claimed here, connection cards waiting for it are dropped, and one in
    /// its opening's snapshot is not put up (`turnsEndedUnclaimed`).
    func turnEnded(inSession session: String, on client: GatewayClient) {
        guard client === self.client else { return }
        for chat in chats.values { chat.questions.turnEnded(inSession: session, on: client) }
        // Requests held for a look again are over too, as shown ones are; noted as ended so a
        // snapshot taken before this end does not bring them back either.
        if let held = heldForRecheck[session] {
            let over = held.filter { if case .prompt = $0.question.route { false } else { $0.client === client } }
            let kept = held.filter { entry in !over.contains { $0.question.id == entry.question.id && $0.client === entry.client } }
            heldForRecheck[session] = kept.isEmpty ? nil : kept
            endedLately = Array((endedLately + over.map { EndedQuestion(id: $0.question.id, session: session) }).suffix(200))
        }
        let owner = liveSessions[session]
        let isIdleHere = owner.map { chats[$0.bot]?.isWorking != true } ?? true
        if isIdleHere {
            // A turn completed on another device (including in a session already claimed here
            // while this device is idle, or under a live session alias): refresh the roster and
            // reload the active visible chat if it matches.
            refreshSoon()
            if appMode == .bots, let bot = selected, let chat = chats[bot.id], !chat.isWorking,
               owner?.bot == bot.id || bot.chat?.liveID == session || bot.chat?.id == session || chat.browserWatchSessionID == session {
                Task { await chat.load(bot, from: self) }
            }
            if appMode == .chats, let regular = selectedRegularChat {
                let regularKey = ChatTarget.regularKey(regular.id)
                if let model = chats[regularKey], !model.isWorking,
                   owner?.bot == regularKey || regular.id == session || model.browserWatchSessionID == session {
                    catchUpRegularShowing(force: true)
                }
            }
        }
        guard owner == nil else { return }
        turnsEndedUnclaimed[session] = .now
        if turnsEndedUnclaimed.count > 50, let oldest = turnsEndedUnclaimed.min(by: { $0.value < $1.value })?.key { turnsEndedUnclaimed[oldest] = nil }
        // The cards known for this chat were the ended turn's: over, by their own ids. So are
        // requests heard before the chat was claimed, as `ChatQuestions.turnEnded` takes them
        // for a chat that is shown: the older route drops one another app answered without a
        // word, so one kept here could come back answered (#46). A session authority's prompt
        // is settled by its own event and is kept.
        var over = Set(connectionUpdates.filter { $0.value.client === client && $0.value.session == session }.map(\.key))
        if let waiting = unclaimed[session] {
            for entry in waiting {
                if case .prompt = entry.question.route { continue }
                over.insert(entry.question.id)
            }
            let left = waiting.filter { if case .prompt = $0.question.route { true } else { false } }
            unclaimed[session] = left.isEmpty ? nil : left
        }
        endedLately = Array((endedLately + over.map { EndedQuestion(id: $0, session: session) }).suffix(200))
    }

    /// Puts a question up in a chat; a connection card as the newest word heard on it says.
    private func put(_ question: BotQuestion, in chat: ChatModel, on client: GatewayClient) {
        chat.questions.ask(question, on: client, notBefore: chat.newestShown)
        if case .connection = question.kind, let heard = connectionUpdates[question.id], heard.client === client {
            chat.questions.connectionChanged(heard.update, inSession: heard.session ?? question.sessionID, on: client)
        }
    }

    /// The gateway says what has changed on a connection card. Kept, newest first, for a card
    /// whose chat is still being opened; one that is over is noted as ended, so an opening's
    /// snapshot taken before it ended does not put it up again.
    func connectionChanged(_ update: ConnectionRequest, inSession sessionID: String?, on client: GatewayClient) {
        guard client === self.client else { return }
        // Kept for the card until it settles or its deadline passes, whatever is shown.
        connectionMemory.heard(update, as: memoryKey(update.opID, inSession: sessionID), inSession: sessionID)
        if let kept = connectionUpdates[update.opID], kept.client === client, kept.update.updated(by: update) == nil {
            // Not newer than one already heard: moves nothing.
        } else {
            connectionUpdatesHeard += 1
            connectionUpdates[update.opID] = (update, sessionID, client, connectionUpdatesHeard)
            // Kept for cards still open first; of the rest, the one heard of longest ago goes.
            if connectionUpdates.count > 50, let oldest = connectionUpdates.min(by: {
                ($0.value.update.isSettled ? 0 : 1, $0.value.order) < ($1.value.update.isSettled ? 0 : 1, $1.value.order)
            })?.key {
                connectionUpdates[oldest] = nil
            }
        }
        if update.isSettled {
            let ended = EndedQuestion(id: update.opID, session: sessionID)
            endedLately = Array((endedLately + [ended]).suffix(200))
            for (session, waiting) in unclaimed {
                let left = waiting.filter { !(ended.names($0.question) && $0.client === client) }
                unclaimed[session] = left.isEmpty ? nil : left
            }
        }
        for chat in chats.values { chat.questions.connectionChanged(update, inSession: sessionID, on: client) }
    }

    /// A question from the gateway, for whichever bot's chat it was put in.
    func asked(_ question: BotQuestion, on client: GatewayClient) {
        guard client === self.client, !endedLately.contains(where: { $0.names(question) }) else { return }
        if case .connection(let card) = question.kind {
            connectionMemory.heard(card, as: memoryKey(card.opID, inSession: question.sessionID), inSession: question.sessionID)
        }
        if let owner = liveSessions[question.sessionID], owner.client === client, let chat = chats[owner.bot] {
            put(question, in: chat, on: client)
            return
        }
        // Its chat has not been opened here yet. Keep it and try to open its bot's chat in the
        // background so it can be shown; only a question for a chat that belongs to no bot here
        // (or cannot be opened) is declined once the wait and any claim under way end.
        var waiting = unclaimed[question.sessionID, default: []]
        guard !waiting.contains(where: { $0.question.id == question.id }) else { return }
        let isFirstForSession = waiting.isEmpty
        waiting.append((question, client))
        if waiting.count > 10 { client.declineSoon(waiting.removeFirst().question) }
        unclaimed[question.sessionID] = waiting
        unclaimedGeneration += 1
        if isFirstForSession { claimUnclaimed(sessionID: question.sessionID, on: client) }
        let wait = unclaimedWait
        let thisLoad = loadCount
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self else { return }
            await self.waitForBackgroundClaims(in: thisLoad)
            guard var left = self.unclaimed[question.sessionID],
                  let index = left.firstIndex(where: { $0.question.id == question.id && $0.client === client }) else { return }
            left.remove(at: index)
            self.unclaimed[question.sessionID] = left.isEmpty ? nil : left
            client.declineSoon(question)
        }
    }

    /// Tries to find which bot owns an unclaimed session and open its chat in the background,
    /// so a question arriving for a chat not yet opened is shown instead of declined.
    private func claimUnclaimed(sessionID: String, on client: GatewayClient) {
        let thisLoad = loadCount
        if let bot = bots.first(where: { $0.chat?.id == sessionID || $0.chat?.liveID == sessionID }) {
            Task { [weak self] in await self?.openInBackground(bot, on: client, in: thisLoad) }
            return
        }
        // Not a bot's chat as far as the roster knows: perhaps a regular chat's.
        lookForRegularQuestions()
        if bots.contains(where: { $0.chat != nil }) {
            lookForQuestions(of: bots, everyBot: true)
        } else if !bots.isEmpty {
            refreshSoon()
        }
    }

    /// Waits for any background look, roster refresh, or chat opening already under way for
    /// `thisLoad`, so a question whose chat is being opened is not declined while in flight.
    private func waitForBackgroundClaims(in thisLoad: Int) async {
        while thisLoad == loadCount {
            if let refreshing, refreshing.load == thisLoad {
                await refreshing.task.value
                continue
            }
            if let task = lookingTask, lookingIn == thisLoad {
                await task.value
                continue
            }
            if let opening = openingInBackground.values.first(where: { $0.load == thisLoad }) {
                await opening.task.value
                continue
            }
            if let regularLooking, regularLooking.load == thisLoad {
                await regularLooking.task.value
                continue
            }
            break
        }
    }

    /// Opens a bot's chat in the background to pick up any question waiting in it, joining an
    /// opening already under way for the same bot, client, and target chat id.
    private func openInBackground(_ bot: Bot, on client: GatewayClient, in thisLoad: Int) async {
        guard let chat = bot.chat else { return }
        if let existing = openingInBackground[bot.id],
           existing.load == thisLoad, existing.client === client, existing.liveID == chat.liveID {
            await existing.task.value
            return
        }
        let task = Task { [weak self] in
            guard let open = try? await client.openChat(chat, profile: bot.name),
                  let self, thisLoad == self.loadCount, client === self.client,
                  // A reply for a chat the bot has since moved on from (a newer chat opened
                  // meanwhile) must not take the place of the newer one.
                  self.bots.first(where: { $0.id == bot.id })?.chat?.liveID == chat.liveID else { return }
            self.chatOpened(open, of: bot, on: client)
        }
        openingInBackground[bot.id] = (thisLoad, client, chat.liveID, task)
        await task.value
        if openingInBackground[bot.id]?.task == task { openingInBackground[bot.id] = nil }
    }

    /// The gateway says a question is over: only the one it names, in the chat it names.
    private func questionEnded(_ id: String, inSession sessionID: String?, on client: GatewayClient, reason: String?) {
        guard client === self.client else { return }
        let ended = EndedQuestion(id: id, session: sessionID)
        endedLately = Array((endedLately + [ended]).suffix(200))
        for chat in chats.values { chat.questions.ended(id, inSession: sessionID, on: client, reason: reason) }
        for (session, waiting) in unclaimed {
            let left = waiting.filter { !(ended.names($0.question) && $0.client === client) }
            unclaimed[session] = left.isEmpty ? nil : left
        }
    }

    /// A connection in use has gone. Questions put on it can no longer be answered there; the
    /// chats they were in are opened again on the next connection, which hands them back if
    /// the bot is still waiting.
    private func questionsLost(on client: GatewayClient) {
        for chat in chats.values { chat.questions.lost(on: client) }
        liveSessions = liveSessions.filter { $0.value.client !== client }
        unclaimed = unclaimed.compactMapValues { waiting in
            let left = waiting.filter { $0.client !== client }
            return left.isEmpty ? nil : left
        }
        heldForRecheck = heldForRecheck.compactMapValues { held in
            let left = held.filter { $0.client !== client }
            return left.isEmpty ? nil : left
        }
        if client === self.client {
            endedLately = []
            turnsEndedUnclaimed = [:]
        }
        connectionUpdates = connectionUpdates.filter { $0.value.client !== client }
        // What cards asked for is kept over a reconnect to the same gateway (Hermes keeps no
        // value from a partial approval); leaving the gateway clears it.
    }

    /// The load a look for chats that may be waiting on the person is under way in. One left
    /// from an earlier load, or another connection, holds nothing up.
    private var lookingIn: Int?
    private var lookingTask: Task<Void, Never>?
    private var isLookingForQuestions: Bool { lookingIn == loadCount }
    /// Chats being opened in the background to pick up waiting questions, keyed by bot, client
    /// and target chat id so a replacement chat or new connection never joins a stale open.
    private var openingInBackground: [Bot.ID: (load: Int, client: GatewayClient, liveID: String, task: Task<Void, Never>)] = [:]
    /// Counts unclaimed questions added on this gateway and the latest generation for which a
    /// roster refresh was already run, so each newly arrived unclaimed question gets one refresh
    /// without looping on truly unknown sessions.
    private var unclaimedGeneration = 0
    private var unclaimedRefreshedThrough = 0
    /// Looks asked for while one was under way, made one: done when it ends, with the roster
    /// and the bot showing as they are then, so a bot listed meanwhile is not passed over.
    private var lookAgain: (ids: Set<Bot.ID>, everyBot: Bool, including: Set<Bot.ID>)?

    /// Opens on the connection in use the chats of these bots whose agents are at work on the
    /// gateway, so that a question one of them is waiting on is shown without the person
    /// having to send anything (a question asked before this app was started, or in a turn
    /// begun elsewhere). Only chats the gateway lists as at work are opened, so no idle bot is
    /// woken; one already attached on this connection is left unless it was replaced, released,
    /// or missed a waiting question. A gateway that will not list them is not asked to.
    /// Where the session authority handles chats each bot is asked about on its own, so after
    /// the first look only the bot showing and any bot whose chat just changed are (`everyBot` false).
    func lookForQuestions(of bots: [Bot], everyBot: Bool = true, including: Set<Bot.ID> = []) {
        // No chat to look at (as when the roster is not read yet): nothing to do, and nothing
        // held up by doing it.
        guard let client, !cannotListChatsAtWork, bots.contains(where: { $0.chat != nil }) else { return }
        guard !isLookingForQuestions else {
            lookAgain = (
                (lookAgain?.ids ?? []).union(bots.map(\.id)),
                (lookAgain?.everyBot ?? false) || everyBot,
                (lookAgain?.including ?? []).union(including)
            )
            return
        }
        let thisLoad = loadCount
        let showing = selectedID
        lookingIn = thisLoad
        lookingTask = Task {
            defer {
                if lookingIn == thisLoad {
                    lookingIn = nil
                    lookingTask = nil
                    if let again = lookAgain {
                        lookAgain = nil
                        lookForQuestions(
                            of: self.bots.filter { again.ids.contains($0.id) },
                            everyBot: again.everyBot, including: again.including
                        )
                    }
                }
            }
            // Which way to ask is known only once the gateway has greeted this connection.
            let authority = await client.sessionAuthorityOnceGreeted()
            let candidates = bots.filter { $0.chat != nil && (everyBot || !authority || $0.id == showing || including.contains($0.id)) }
            var atWork: [ChatAtWork] = []
            // One bot's list that could not be had does not hide what the others' say, nor
            // the reading of the roster below for a question no list matched.
            var someListFailed = false
            for profile in authority ? candidates.map(\.name) : [nil] {
                do {
                    atWork += try await client.chatsAtWork(profile: profile)
                } catch GatewayError.unsupported {
                    if client === self.client { cannotListChatsAtWork = true }
                    return
                } catch {
                    someListFailed = true
                }
            }
            for bot in candidates {
                guard thisLoad == loadCount, client === self.client, let chat = bot.chat else { return }
                let ids: Set<String> = [chat.id, chat.liveID]
                guard let matched = atWork.first(where: {
                    ($0.mayBeAsking || unclaimed[$0.id] != nil || unclaimed[$0.storedID] != nil) && (ids.contains($0.storedID) || ids.contains($0.id))
                }) else { continue }
                let attached = liveSessions[matched.id]?.bot == bot.id && liveSessions[matched.id]?.client === client
                let missedWaiting = matched.status == "waiting" && !isWaiting(bot)
                let movedElsewhere = including.contains(bot.id) && !isWorking(bot)
                guard !attached || missedWaiting || movedElsewhere else { continue }
                await openInBackground(bot, on: client, in: thisLoad)
            }
            // An unclaimed question in a brand-new chat not yet listed on our cached roster: read
            // the roster once for the current unclaimed generation so that bot gets its chat and
            // can be opened. On the session authority, bots without a chat were skipped above so
            // `atWork` will not list them yet.
            if unclaimedRefreshedThrough < unclaimedGeneration, thisLoad == loadCount, client === self.client, !unclaimed.isEmpty {
                let unmatched = authority || someListFailed || atWork.contains { row in
                    (unclaimed[row.id] != nil || unclaimed[row.storedID] != nil) && !self.bots.contains { bot in
                        guard let chat = bot.chat else { return false }
                        return chat.id == row.storedID || chat.liveID == row.storedID || chat.id == row.id || chat.liveID == row.id
                    }
                }
                if unmatched {
                    unclaimedRefreshedThrough = unclaimedGeneration
                    _ = await refreshBots()
                }
            }
        }
    }

    /// This gateway answered `session.active_list` as unknown.
    private var cannotListChatsAtWork = false

    /// A look for regular chats that may be waiting on the person, and the load it is for.
    private var regularLooking: (load: Int, task: Task<Void, Never>)?
    private var regularLookAgain = false

    /// As `lookForQuestions`, for regular chats: opens on the connection in use those the
    /// gateway lists as at work (or that a question has come for) and that are not open here,
    /// so a question asked in one before it was opened in this app is shown, not declined.
    /// Only chats this app lists are opened, and never an idle one.
    func lookForRegularQuestions() {
        guard let client, !cannotListChatsAtWork, !regularState.chats.isEmpty else { return }
        let thisLoad = loadCount
        if let regularLooking, regularLooking.load == thisLoad {
            regularLookAgain = true
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            let authority = await client.sessionAuthorityOnceGreeted()
            let atWork: [ChatAtWork]
            do {
                atWork = try await client.chatsAtWork(profile: authority ? "default" : nil)
            } catch GatewayError.unsupported {
                if client === self.client { self.cannotListChatsAtWork = true }
                return
            } catch {
                return
            }
            for row in atWork where row.mayBeAsking || self.unclaimed[row.id] != nil || self.unclaimed[row.storedID] != nil {
                guard thisLoad == self.loadCount, client === self.client else { return }
                guard let chat = self.regularState.chats.first(where: { $0.id == row.storedID || $0.id == row.id }),
                      !self.regularState.deletingIDs.contains(chat.id) else { continue }
                let key = ChatTarget.regularKey(chat.id)
                let attached = self.liveSessions[row.id]?.bot == key && self.liveSessions[row.id]?.client === client
                let missedWaiting = row.status == "waiting" && !self.isWaiting(for: chat)
                guard !attached || missedWaiting else { continue }
                guard let open = try? await client.openChat(chat.chatRef, profile: chat.profile),
                      thisLoad == self.loadCount, client === self.client, self.isListedRegular(chat.id) else { continue }
                self.chatOpened(open, of: ChatTarget(chat), on: client)
            }
        }
        regularLooking = (thisLoad, task)
        Task { [weak self] in
            await task.value
            guard let self, self.regularLooking?.task == task else { return }
            self.regularLooking = nil
            if self.regularLookAgain {
                self.regularLookAgain = false
                self.lookForRegularQuestions()
            }
        }
    }

    /// Reopens chats whose questions went with the last connection. On returning to the
    /// foreground, check those still shown too, even if the socket appears to be alive.
    private func askAgain(on client: GatewayClient, in thisLoad: Int, includingOpen: Bool = false) {
        let targets = bots.map(ChatTarget.init) + regularState.chats.map(ChatTarget.init)
        let waiting = targets.filter { target in
            guard target.storedChat != nil, let questions = chats[target.key]?.questions else { return false }
            return !questions.lost.isEmpty || (includingOpen && questions.isWaiting)
        }
        guard !waiting.isEmpty else { return }
        Task {
            await client.answerQuestions()
            for target in waiting {
                guard thisLoad == loadCount, client === self.client else { return }
                guard let stored = target.storedChat, let questions = chats[target.key]?.questions else { continue }
                let before = questions.lost + (includingOpen ? questions.open : [])
                guard !before.isEmpty, let open = try? await client.openChat(stored, profile: target.profile),
                      thisLoad == loadCount, client === self.client, isWatchedClientAlive,
                      chats[target.key]?.questions === questions else { continue }
                if let bot = target.bot {
                    guard !deleting.contains(bot.id), bots.first(where: { $0.id == bot.id })?.chat?.liveID == stored.liveID else { continue }
                } else if !isListedRegular(stored.id) { continue }
                chatOpened(open, of: target, on: client)
                questions.reconcile(before, with: open, on: client)
            }
        }
    }

    /// What a bot is waiting on the person for, if anything.
    public func waitingText(for bot: Bot) -> String? {
        guard !deleting.contains(bot.id), let first = chats[bot.id]?.questions.open.first else { return nil }
        return Self.waitingText(for: first.question.kind)
    }

    public static func waitingText(for kind: BotQuestion.Kind) -> String {
        switch kind {
        case .approval: "Waiting for approval"
        case .clarify: "Waiting for your answer"
        case .secret: "Waiting for a secret"
        case .sudo: "Waiting for a password"
        case .checkoutCVC: "Waiting for a security code"
        case .vaultSaveLogin: "Waiting for sign-in"
        case .vaultCode: "Waiting for a verification code"
        case .connection: "Waiting to connect"
        }
    }

    public func isWaiting(_ bot: Bot) -> Bool {
        !deleting.contains(bot.id) && chats[bot.id]?.questions.isWaiting == true
    }

    /// Whether a bot's row, tile, rail face or search result carries the blue dot: unread, or
    /// waiting on an answer in a chat not currently in front of the person.
    public func showsDot(for bot: Bot) -> Bool {
        unread.contains(bot.id) || (isWaiting(bot) && !(bot.id == selectedID && botIsLookedAt))
    }

    /// Every bot carrying a blue dot, for View Unread to step through.
    var needsAttention: Set<Bot.ID> {
        unread.union(bots.filter { isWaiting($0) && !($0.id == selectedID && botIsLookedAt) }.map(\.id))
    }

    /// When bots stop to ask leave, as Settings shows it.
    public enum Approvals: Equatable {
        /// Not read yet, or a read before the setting was ever offered did not settle:
        /// Settings shows nothing.
        case unknown
        /// Discovered on first check that this gateway does not offer per-bot approvals:
        /// Settings shows nothing.
        case unavailable
        /// Every bot listed by the gateway just now has this mode.
        case every(ApprovalMode)
        /// The bots listed by the gateway just now differ.
        case mixed
        /// Being read or changed just now: what was shown before is no longer known to hold.
        case checking
        /// The gateway did not confirm every bot's mode, or the connection or bots changed
        /// since it did. Nothing said before is shown in its place; Settings offers Try Again.
        case unconfirmed
    }

    public private(set) var approvals = Approvals.unknown
    /// Why the approval mode is not confirmed, or why a change did not go through everywhere.
    public private(set) var approvalsProblem: String?
    /// Once this gateway has been seen to offer per-bot approvals, the card stays shown
    /// (with Try Again when unconfirmed) until the gateway is left.
    private var approvalsOffered = false
    /// The connection and exact bot set for which the currently shown mode was confirmed.
    private var approvalsClient: GatewayClient?
    private var approvalsBots: Set<String>?
    /// What the person's last change asked for and what kept it from every bot, kept across
    /// rechecks until they ask again or the gateway confirms what they asked for.
    private var approvalsChangeNote: (asked: ApprovalMode, problem: String)?
    /// Why the latest move of `approvalsEpoch` that was not a change of bots happened, so a
    /// check it stopped says that rather than blaming the bots.
    private var approvalsInterruption: String?
    /// Counts readings and changes as they begin. Only the latest may say what is shown;
    /// leaving the gateway counts too, so nothing begun for it says anything after.
    private var approvalsAsked = 0
    /// Monotonic generation bumped whenever roster membership, connection liveness, or a
    /// chat `/approvals` command changes state that could outdate an in-flight check.
    private var approvalsEpoch = 0
    /// The change of every bot's mode under way, by its count. Held until that change has
    /// unwound, even once overtaken by leaving the gateway; Settings offers no other change
    /// meanwhile, while it is the latest ask.
    private var settingApprovals: Int?
    public var isSettingApprovals: Bool { settingApprovals != nil && settingApprovals == approvalsAsked }
    /// The writes of the last change, done once they have unwound. A change waits for the one
    /// before, even one overtaken by leaving the gateway and coming back, so two never reach a
    /// bot out of order from this app. A write already on the wire when its connection drops
    /// may still land late on the gateway: only a revision on the gateway's config could order that.
    private var approvalsWrites: Task<Void, Never>?
    /// Timeout per RPC for reading or changing approval modes. Shortened in tests.
    var approvalRequestTimeout: Duration = .seconds(30)
    /// How often an open Settings panel quietly re-proves a shown mode against the gateway,
    /// since Hermes emits no push event when another client creates/deletes a bot or changes
    /// `approvals.mode` on idle bots. Shortened in tests.
    public var approvalsRecheckInterval: Duration = .seconds(5)

    private enum ApprovalsAsk: Equatable { case read, set(ApprovalMode) }
    private enum ApprovalsFound {
        /// The gateway has just confirmed what every bot it lists has.
        /// `through`: the number of the last bot list the connection had heard when it was proved.
        case confirmed(Approvals, bots: Set<String>, on: GatewayClient, problem: String?, through: Int)
        /// The gateway does not offer per-bot approvals.
        case unavailable(problem: String?)
        /// Nothing the gateway has just confirmed can be shown.
        case unconfirmed(problem: String?)
    }

    /// Reads every bot's approval mode straight from the gateway's own profile list.
    public func readApprovals() async { await askApprovals(.read, quiet: false) }

    /// Quietly re-proves the mode while Settings remains open, without flickering "Checking…".
    /// Updates the shown mode if the gateway changed, expires to Not confirmed if the recheck
    /// fails, and keeps asking from Not confirmed, or from a first read that did not settle,
    /// so a passing failure heals by itself. A gateway found not to offer it is not asked again.
    public func recheckApprovals() async {
        guard !isSettingApprovals else { return }
        switch approvals {
        case .every, .mixed, .unconfirmed, .unknown: await askApprovals(.read, quiet: true)
        case .checking, .unavailable: break
        }
    }

    /// Sets every bot's approval mode (from the gateway's own profile list), then reads them
    /// back and verifies the profile list did not change. One change at a time.
    public func setApprovals(_ mode: ApprovalMode) async {
        guard !isSettingApprovals else { return }
        approvalsChangesAsked += 1
        approvalsLastEvery = nil
        approvalsChangeNote = nil
        await askApprovals(.set(mode), quiet: false)
    }

    /// Changes of every bot's mode asked for, so a mode carried to a new bot is not written over one asked since.
    private var approvalsChangesAsked = 0
    /// Changes of a bot's mode in chat (`/approvals`), for the same reason (GLM on PR 60).
    private var approvalsChatChanges = 0
    /// The mode the gateway last confirmed for every bot, kept apart from what is shown, so a bot
    /// made just after another (when what is shown is Not confirmed) is still given it (GLM,
    /// SWE-2.1 on PR 60). Let go when a read finds otherwise, a change is asked for, a chat
    /// changes a bot's mode, or the gateway is left.
    private var approvalsLastEvery: ApprovalMode?
    /// Writes of approval modes under way, which every chat holds its messages for.
    let approvalsHold = ApprovalsHold()

    /// Try Again: the person moving on from what was said before, so the last change's note goes.
    public func tryApprovalsAgain() async {
        guard !isSettingApprovals else { return }
        approvalsChangeNote = nil
        await askApprovals(.read, quiet: false)
    }

    /// Called when `/approvals <mode>` begins or finishes in chat so an open Settings panel
    /// never keeps showing an outdated mode or lets a concurrent check confirm one.
    func approvalsChangedInChat() {
        approvalsChatChanges += 1
        approvalsLastEvery = nil
        approvalsChangeNote = nil
        approvalsStateChanged(because: "A bot's approval mode was changed in chat.", interrupting: true)
    }

    /// `interrupting`: the reason is not a change of bots, and a check it stops says so.
    private func approvalsStateChanged(because reason: String, interrupting: Bool = false) {
        approvalsEpoch += 1
        approvalsInterruption = interrupting ? reason : nil
        invalidateApprovals(because: reason)
    }

    private func invalidateApprovals(because reason: String) {
        switch approvals {
        case .every, .mixed:
            approvals = .unconfirmed
            approvalsProblem = withChangeNote(reason)
            approvalsClient = nil
            approvalsBots = nil
        default: break
        }
    }

    /// A bot list heard on a connection: a claim proved there for other bots no longer holds.
    /// Every bot list heard lately, by connection and number, so a check about to confirm can be
    /// held to any that came after the ones it read, whether or not a claim was shown when they came.
    private var approvalsListings: [(client: ObjectIdentifier, number: Int, names: Set<String>)] = []
    /// The highest number let go of from `approvalsListings`, by connection.
    private var approvalsListingsLost: [ObjectIdentifier: Int] = [:]
    /// The number of the last bot list the shown claim was proved through.
    private var approvalsThrough: Int?
    /// Runs after a check's last read and before it confirms, so a test can have a bot list
    /// arrive in between. For tests.
    var approvalsWillCommit: (@MainActor () async -> Void)?

    /// Which bots refused the latest change, by its count, kept apart from why it stopped so the
    /// note left afterwards is only that (Sol, round 6).
    private var approvalsRefused: (ask: Int, text: String)?

    /// A reason, with what else is known to have gone wrong after it when that is not already said.
    private func joined(_ reason: String, _ problem: String?) -> String {
        guard let problem, !reason.contains(problem) else { return reason }
        return "\(reason) \(problem)"
    }

    /// Why the shown state is what it is, with what kept the person's last change from every
    /// bot after it when that is not already said.
    private func withChangeNote(_ reason: String?) -> String? {
        guard let note = approvalsChangeNote?.problem else { return reason }
        guard let reason, !reason.contains(note) else { return reason ?? note }
        return "\(reason) \(note)"
    }

    /// A bot list heard on a connection: kept for a check about to confirm, and a shown claim
    /// proved there before it, for other bots, no longer holds (Sol, rounds 4 and 5).
    private func approvalsHeard(_ number: Int, _ names: Set<String>, on heardOn: GatewayClient) {
        let id = ObjectIdentifier(heardOn)
        approvalsListings.append((id, number, names))
        if approvalsListings.count > 256 {
            let gone = approvalsListings.removeFirst()
            approvalsListingsLost[gone.client] = max(approvalsListingsLost[gone.client] ?? 0, gone.number)
        }
        guard heardOn === approvalsClient, let proven = approvalsBots, let through = approvalsThrough,
              number > through, names != proven else { return }
        invalidateApprovals(because: "The bots on the gateway changed since this was read.")
    }

    /// Whether a bot list heard on `client` after number `through` names other bots, or may have.
    private func approvalsContradicted(_ bots: Set<String>, on client: GatewayClient, after through: Int) -> Bool {
        let id = ObjectIdentifier(client)
        if let lost = approvalsListingsLost[id], lost > through { return true }
        return approvalsListings.contains { $0.client == id && $0.number > through && $0.names != bots }
    }

    private func invalidateApprovalsIfRosterChanged(to names: Set<String>) {
        if let proven = approvalsBots, names != proven {
            approvalsStateChanged(because: "The bots on the gateway changed since this was read.")
        }
    }

    private func approvalsConnectionChanged(replacedBy next: GatewayClient? = nil, lost: GatewayClient? = nil) {
        if let lost {
            approvalsEpoch += 1
            approvalsInterruption = "Lost the connection to the gateway."
            if approvalsClient === lost {
                invalidateApprovals(because: "Lost the connection to the gateway.")
            }
        } else if let confirmed = approvalsClient, confirmed !== next {
            approvalsEpoch += 1
            approvalsInterruption = "The connection to the gateway changed meanwhile."
            invalidateApprovals(because: "The connection to the gateway changed since this was read.")
        }
        // A fresh connection on a gateway where the setting was never offered may now offer it.
        if next != nil, !approvalsOffered, approvals == .unavailable {
            approvals = .unknown
        }
    }

    /// The one place the approval mode shown changes. While an explicit ask runs, an already-offered
    /// setting shows "Checking…" (or "Saving…") and drops its previous claim; however the ask ends,
    /// it settles into a mode the gateway just confirmed for every bot it lists, or Not confirmed
    /// with Try Again (or hidden if never offered). An ask overtaken by a later one leaves the
    /// showing to that one. A reading during a change is left to the change's own readback.
    private func askApprovals(_ ask: ApprovalsAsk, quiet: Bool) async {
        guard !isSettingApprovals else { return }
        // While a change is written, no message goes in any chat, those made meanwhile too: it
        // would run under the mode being left (Codex and SWE-2.1 on PR 60).
        let hold = approvalsHold
        let holds = if case .set = ask { true } else { false }
        if holds { hold.count += 1 }
        defer { if holds { hold.count -= 1 } }
        approvalsAsked += 1
        let thisAsk = approvalsAsked
        if case .set = ask {
            settingApprovals = thisAsk
            approvalsOffered = true
        }
        // What was said about an earlier ask is not shown under "Checking…" or "Saving…".
        if !quiet { approvalsProblem = nil }
        if approvalsOffered, !quiet {
            approvals = .checking
            approvalsClient = nil
            approvalsBots = nil
        }
        // Default outcome if any unforeseen exit path unwinds this call.
        var found = ApprovalsFound.unconfirmed(problem: nil)
        defer {
            // A bot list heard after the last one the check read, naming other bots, outweighs it,
            // however its word reached here.
            if case .confirmed(_, let bots, let on, let problem, let through) = found,
               approvalsContradicted(bots, on: on, after: through) {
                found = .unconfirmed(problem: joined(ask == .read
                    ? "The bots on the gateway changed while this was read."
                    : "The bots on the gateway changed meanwhile, so not every bot may have it.", problem))
            }
            if settingApprovals == thisAsk { settingApprovals = nil }
            if thisAsk == approvalsAsked {
                // Closing Settings cancels a quiet background recheck; leave an already-settled
                // state alone instead of flashing Not confirmed behind a closed panel.
                if quiet, Task.isCancelled {
                    // Nothing to change: a quiet recheck never entered `.checking`.
                } else {
                    if case .set(let asked) = ask {
                        let refused = approvalsRefused?.ask == thisAsk ? approvalsRefused?.text : nil
                        switch found {
                        case .confirmed(.every(asked), _, _, _, _): approvalsChangeNote = nil
                        case .confirmed(_, _, _, let problem?, _), .unconfirmed(let problem?):
                            approvalsChangeNote = (asked, refused ?? problem)
                        case .unavailable:
                            if let refused { approvalsChangeNote = (asked, refused) }
                        default: break
                        }
                    }
                    switch found {
                    case .confirmed(let shown, let bots, let on, var problem, let through):
                        if let note = approvalsChangeNote {
                            // A quiet recheck keeps saying why the last change did not reach
                            // every bot, until the gateway holds what was asked for.
                            if shown == .every(note.asked) { approvalsChangeNote = nil } else { problem = problem ?? note.problem }
                        }
                        approvalsOffered = true
                        approvals = shown
                        if case .every(let mode) = shown { approvalsLastEvery = mode } else { approvalsLastEvery = nil }
                        approvalsBots = bots
                        approvalsClient = on
                        approvalsThrough = through
                        approvalsProblem = problem
                    case .unavailable(let problem):
                        approvalsBots = nil
                        approvalsClient = nil
                        if approvalsOffered {
                            approvals = .unconfirmed
                            approvalsProblem = withChangeNote(problem ?? (quiet ? approvalsProblem : nil))
                        } else {
                            approvals = .unavailable
                            approvalsProblem = nil
                        }
                    case .unconfirmed(let problem):
                        approvalsBots = nil
                        approvalsClient = nil
                        if approvalsOffered {
                            // Do not clobber a more specific invalidation reason recorded while
                            // a quiet recheck was in flight.
                            let keepExisting = quiet && approvals == .unconfirmed && problem == nil
                            approvals = .unconfirmed
                            approvalsProblem = withChangeNote(keepExisting ? approvalsProblem : problem)
                        } else {
                            approvals = .unknown
                            approvalsProblem = nil
                        }
                    }
                }
            }
        }
        found = await findApprovals(ask, thisAsk)
    }

    /// Runs one reading or change against the gateway's own `profiles.list` bookends.
    /// Called only by `askApprovals`.
    private func findApprovals(_ ask: ApprovalsAsk, _ thisAsk: Int) async -> ApprovalsFound {
        let timeout = approvalRequestTimeout
        let thisLoad = loadCount
        let client: GatewayClient
        do {
            client = try await self.client(in: thisLoad)
        } catch is CancellationError {
            if case .set = ask {
                return .unconfirmed(problem: "The change was stopped before it reached every bot.")
            }
            return .unconfirmed(problem: nil)
        } catch {
            if case .set = ask {
                return .unconfirmed(problem: "Couldn't change it: the gateway couldn't be reached.")
            }
            return .unconfirmed(problem: nil)
        }

        // Captured after acquiring `client` (and for `.set`, after waiting on prior writes), so
        // any roster, connection, or chat `/approvals` change during the check aborts confirmation.
        var startingEpoch = approvalsEpoch
        // Every `profiles.list` answer this connection hears from here on, whoever asked for it
        // and whatever became of it, must list the bots the check proves (Sol, SWE-2.1, round 3).
        var listingsFrom = await client.listingMark()

        /// Still the latest ask, of the same load and epoch on the same live connection: what the
        /// gateway says now may be shown. Checked before each step and before confirming.
        func stillAsked() -> Bool {
            thisAsk == approvalsAsked && thisLoad == loadCount && approvalsEpoch == startingEpoch
                && client === self.client && (client !== watchedClient || isWatchedClientAlive) && !Task.isCancelled
        }
        let botsChanged = ask == .read
            ? "The bots on the gateway changed while this was read."
            : "The bots on the gateway changed meanwhile, so not every bot may have it."
        func stopped(_ problem: String? = nil) -> ApprovalsFound {
            if thisLoad == loadCount, thisAsk == approvalsAsked, approvalsEpoch != startingEpoch, !Task.isCancelled {
                return .unconfirmed(problem: joined(approvalsInterruption ?? botsChanged, problem))
            }
            if case .set = ask {
                return .unconfirmed(problem: joined("The change was stopped before it reached every bot.", problem))
            }
            return .unconfirmed(problem: problem)
        }
        func transportProblem(_ error: any Error) -> String {
            switch error {
            case is CancellationError:
                return "The change was stopped before it reached every bot."
            case GatewayError.timedOut:
                return "The gateway stopped answering before the change reached every bot."
            case GatewayError.connectionLost, GatewayError.notConnected:
                return "Lost the connection before the change reached every bot."
            case GatewayError.unauthorized:
                return "Couldn't change it: \(text(for: error))"
            default:
                return "Couldn't change it: the gateway didn't answer."
            }
        }

        guard stillAsked() else { return stopped() }

        /// Whether every `profiles.list` answer heard on this connection since the check began
        /// lists these bots.
        func listingsAgree(with names: Set<String>) async -> Int? {
            guard let listed = await client.listings(since: listingsFrom),
                  listed.heard.allSatisfy({ $0 == names }) else { return nil }
            return listed.through
        }
        /// A read that failed: said as what stopped it when something interrupted the check.
        func failed(_ problem: String?) -> ApprovalsFound {
            approvalsEpoch != startingEpoch ? stopped(problem) : .unconfirmed(problem: problem)
        }

        var problem: String?
        let beforeBots: [Bot]
        let beforeNames: Set<String>

        if case .set(let mode) = ask {
            let (unwound, done) = AsyncStream<Void>.makeStream()
            let before = approvalsWrites
            approvalsWrites = Task { for await _ in unwound {} }
            defer { done.finish() }
            await before?.value
            // Re-anchor the epoch and the bot lists heard once prior writes have unwound, before
            // reading `beforeBots`: what came while waiting belongs to no check (SWE-2.1, round 4).
            startingEpoch = approvalsEpoch
            listingsFrom = await client.listingMark()
            guard stillAsked() else { return stopped() }

            do {
                guard try await client.keepsSettingsPerBot() else {
                    return stillAsked() ? .unavailable(problem: "This gateway doesn't allow changing approvals per bot.") : stopped()
                }
            } catch GatewayError.unsupported {
                return stillAsked() ? .unavailable(problem: "This gateway doesn't allow changing approvals.") : stopped()
            } catch {
                return .unconfirmed(problem: transportProblem(error))
            }
            guard stillAsked() else { return stopped() }

            do {
                beforeBots = try await client.allBots(timeout: timeout)
            } catch {
                return .unconfirmed(problem: transportProblem(error))
            }
            guard stillAsked() else { return stopped() }
            beforeNames = Set(beforeBots.map(\.name))
            guard !beforeNames.isEmpty else { return .unavailable(problem: nil) }
            guard await listingsAgree(with: beforeNames) != nil else { return .unconfirmed(problem: botsChanged) }
            guard stillAsked() else { return stopped() }

            // Refusals are noted as they come, so a stop at a later bot still says them (Codex on PR 60).
            var failed: [String] = []
            func refused(_ title: String) {
                failed.append(title)
                let text = "Couldn't change it for \(failed.joined(separator: ", "))."
                problem = text
                approvalsRefused = (thisAsk, text)
            }
            for bot in beforeBots {
                guard stillAsked() else { return stopped(problem) }
                do {
                    let now = try await client.setApprovalMode(mode, of: bot.name, timeout: timeout)
                    if now != mode { refused(bot.title) }
                } catch is CancellationError {
                    return stopped(problem)
                } catch let error as GatewayError {
                    switch error {
                    case .timedOut, .connectionLost, .notConnected, .unauthorized:
                        // Stop at the first transport failure: never multiply timeouts across bots.
                        return .unconfirmed(problem: joined(transportProblem(error), problem))
                    case .unsupported:
                        return stillAsked() ? .unavailable(problem: joined("This gateway doesn't allow changing approvals.", problem)) : stopped(problem)
                    case .rejected(code: 4064, _):
                        return .unconfirmed(problem: joined(botsChanged, problem))
                    case .rejected, .unexpectedReply:
                        // Per-bot refusal (e.g. administrator-managed 4030 or locked 4002):
                        // record the bot and continue so readback shows what the gateway still has.
                        refused(bot.title)
                        if !stillAsked() { return stopped(problem) }
                    }
                } catch {
                    refused(bot.title)
                    if !stillAsked() { return stopped(problem) }
                }
            }
        } else {
            do {
                guard try await client.keepsSettingsPerBot() else {
                    return stillAsked() ? .unavailable(problem: nil) : stopped()
                }
            } catch GatewayError.unsupported {
                return stillAsked() ? .unavailable(problem: nil) : stopped()
            } catch {
                return failed(nil)
            }
            guard stillAsked() else { return stopped() }

            do {
                beforeBots = try await client.allBots(timeout: timeout)
            } catch {
                return failed(nil)
            }
            guard stillAsked() else { return stopped() }
            beforeNames = Set(beforeBots.map(\.name))
            guard !beforeNames.isEmpty else { return .unavailable(problem: nil) }
        }

        var modes: Set<ApprovalMode> = []
        for bot in beforeBots {
            guard stillAsked() else { return stopped(problem) }
            do {
                let mode = try await client.approvalMode(of: bot.name, timeout: timeout)
                // The gateway answered for a bot while this ask is still valid: it offers per-bot approvals.
                if stillAsked() { approvalsOffered = true }
                modes.insert(mode)
            } catch is CancellationError {
                return stopped(problem)
            } catch GatewayError.unsupported {
                // After a change, or once offered, keep Not confirmed with Try Again.
                if case .set = ask { return .unconfirmed(problem: problem) }
                return stillAsked() ? .unavailable(problem: problem) : stopped(problem)
            } catch GatewayError.rejected(code: 4064, _) {
                return .unconfirmed(problem: joined(botsChanged, problem))
            } catch {
                // Stop at the first readback error: never multiply timeouts and never claim a mode.
                return failed(problem)
            }
        }

        // Re-read the gateway's own profile list after readback: a bot added or removed
        // meanwhile would make a claim about every bot untrue.
        guard stillAsked() else { return stopped(problem) }
        let afterBots: [Bot]
        do {
            afterBots = try await client.allBots(timeout: timeout)
        } catch is CancellationError {
            return stopped(problem)
        } catch {
            return failed(problem)
        }
        let afterNames = Set(afterBots.map(\.name))
        let through = await listingsAgree(with: afterNames)
        if let willCommit = approvalsWillCommit { await willCommit() }
        guard stillAsked() else { return stopped(problem) }
        guard afterNames == beforeNames, let through else {
            return .unconfirmed(problem: joined(botsChanged, problem))
        }
        guard let mode = modes.first else { return .unavailable(problem: problem) }
        return .confirmed(modes.count == 1 ? .every(mode) : .mixed, bots: afterNames, on: client, problem: problem, through: through)
    }

    /// What a bot's row says under its name: what it is waiting on the person for, if
    /// anything, else the last thing said in its chat.
    public func rowPreview(for bot: Bot) -> String {
        waitingText(for: bot) ?? previews[bot.id] ?? ""
    }

    /// Keeps outside-the-app cues in step with every bot's and regular chat's open questions.
    func waitingChanged() {
        var openKeys: Set<String> = []
        for bot in bots where !deleting.contains(bot.id) {
            guard let open = chats[bot.id]?.questions.open, !open.isEmpty else { continue }
            for asked in open {
                let key = "\(bot.id)\n\(asked.question.id)"
                openKeys.insert(key)
                if seenQuestionSet.insert(key).inserted {
                    seenQuestions.append(key)
                    if seenQuestions.count > 200 {
                        seenQuestionSet.remove(seenQuestions.removeFirst())
                    }
                    if !isLookedAt {
                        alerts.notify(WaitingAlerts.Notice(
                            id: key, botID: bot.id, botTitle: bot.title,
                            body: Self.waitingText(for: asked.question.kind)
                        ))
                    }
                }
            }
        }
        for chat in regularState.chats where !regularState.deletingIDs.contains(chat.id) {
            let targetKey = ChatTarget.regularKey(chat.id)
            guard let open = chats[targetKey]?.questions.open, !open.isEmpty else { continue }
            for asked in open {
                let key = "\(targetKey)\n\(asked.question.id)"
                openKeys.insert(key)
                if seenQuestionSet.insert(key).inserted {
                    seenQuestions.append(key)
                    if seenQuestions.count > 200 {
                        seenQuestionSet.remove(seenQuestions.removeFirst())
                    }
                    if !isLookedAt {
                        alerts.notify(WaitingAlerts.Notice(
                            id: key, botID: targetKey, botTitle: chat.displayTitle,
                            body: Self.waitingText(for: asked.question.kind)
                        ))
                    }
                }
            }
        }
        let fromGroups = groupNotices()
        openKeys.formUnion(fromGroups.open)
        for notice in fromGroups.new { alerts.notify(notice) }
        alerts.reconcile(openIDs: openKeys)
    }

    /// Whether the connection in use is up just now. For tests.
    var isConnectedNow: Bool { get async { await client?.isConnected ?? false } }

    /// The connection to the gateway a piece of work began on, or a failure if the app has
    /// moved to another since. What changes a gateway asks for this, so nothing meant for
    /// one gateway is ever sent to the next.
    func client(in thisLoad: Int) async throws -> GatewayClient {
        guard thisLoad == loadCount else { throw CancellationError() }
        guard client != nil else { throw GatewayError.notConnected }
        let client = try await connectedClient(for: thisLoad)
        guard thisLoad == loadCount else { throw CancellationError() }
        return client
    }

    /// The connection in use, for what is asked over HTTP, which goes whether or not its
    /// socket is up just now.
    var webClient: GatewayClient? { client }
    #if os(macOS)
    /// A separate Webapp is only useful to the phone if it serves this same installation.
    public func isLocalWebapp(_ endpoint: GatewayEndpoint) async -> Bool {
        guard let client, phase == .loaded, let known = await client.installID,
              case .found(let found) = await GatewayProbe.look(atExactly: endpoint, timeout: 2),
              self.client === client, phase == .loaded else { return false }
        return found.installID == known
    }
    #endif

    public func checkReachability() async -> GatewayReachability? {
        guard phase == .loaded, let client else { return nil }
        let load = loadCount
        let result = await client.checkReachability()
        guard !Task.isCancelled, self.client === client, phase == .loaded, loadCount == load else { return nil }
        return result
    }

    public var connectionID: ObjectIdentifier? { client.map(ObjectIdentifier.init) }
    @ObservationIgnored weak var goalsUnsupportedOn: GatewayClient?

    /// An outgoing message accepted in a permanent bot chat. The phone can
    /// suggest its destination without receiving the words or attachments.
    @ObservationIgnored public var didMessageBot: ((Bot.ID) -> Void)?

    #if os(iOS)
    public private(set) var shareRevision = 0
    @ObservationIgnored public var revokeSharing: (() -> Void)?
    public var hasPendingPictureUpload: Bool { !landLate.isEmpty }

    public func shareAccess() async -> GatewayClient.ShareAccess? {
        guard phase == .loaded, !tokenRefused, let client else { return nil }
        let result = await client.shareAccess()
        guard self.client === client, phase == .loaded, !tokenRefused else { return nil }
        return result
    }
    #endif

    /// Counts changes made to the roster here, ahead of the gateway being read again.
    private var changeCount = 0
    /// Counts readings of the roster as they begin, and the latest one shown, so one that
    /// began earlier and came back later is not shown over it.
    private var readingsBegun = 0
    private var readingShown = 0

    /// Errors where trying another synced address for the same Hermes install makes sense:
    /// transport/reachability errors and private-network changes (never application-level rejections).
    private static func isFailoverError(_ error: any Error) -> Bool {
        switch error {
        case GatewayError.connectionLost, GatewayError.notConnected, GatewayError.timedOut,
             is URLError, is GatewayProblem.NoLongerPrivate:
            return true
        default:
            return false
        }
    }

    /// Reads the roster again without showing it loading, after something changed a bot.
    /// On failure the roster stays as it was. A connection that dropped is made afresh.
    @discardableResult
    func refreshBots() async -> Bool {
        let thisLoad = loadCount
        // A reading begun before a change made here may not have it, and is read again
        // rather than shown over the change.
        for _ in 0..<3 {
            let changes = changeCount
            readingsBegun += 1
            let reading = readingsBegun
            let bots: [Bot]
            var readingClient: GatewayClient?
            do {
                let current = try await client(in: thisLoad)
                readingClient = current
                bots = try await current.listBots()
            } catch {
                guard thisLoad == loadCount, readingClient == nil || readingClient === client else { return false }
                let failedInstallID = await readingClient?.installID
                // A token no longer taken is not tried again and again by the watch.
                if case GatewayError.unauthorized = error, thisLoad == loadCount {
                    // Unless another of the person's devices has been given what it takes now.
                    if await letBackIn(), thisLoad == loadCount {
                        consecutiveUnauthorized = 0
                        await self.client?.disconnect()
                        guard thisLoad == loadCount else { return false }
                        continue
                    }
                    // Or the old LAN IP now belongs to a different Hermes while our real server is
                    // reachable on another synced address (e.g. Tailscale).
                    if await failoverAddress(knownInstallID: failedInstallID), thisLoad == loadCount {
                        consecutiveUnauthorized = 0
                        await self.client?.disconnect()
                        guard thisLoad == loadCount else { return false }
                        continue
                    }
                    guard thisLoad == loadCount else { return false }
                    #if os(macOS)
                    if let helper = local {
                        // On this Mac it was one pass that was refused, and the next is a
                        // new one: the connection and its helper are let go, and the watch
                        // goes on to try again with others.
                        // The connection is kept, closed: the watch tells by it that there
                        // is still a gateway to come back to, and the next try replaces it.
                        resetInterruption()
                        local = nil
                        let refused = client
                        Task {
                            await refused?.disconnect()
                            await helper.stop()
                        }
                        return false
                    }
                    #endif
                    if signIn != nil {
                        resetInterruption()
                        tokenRefused = true
                        phase = .failed(signInEnded)
                        return false
                    }
                    // Don't permanently latch tokenRefused on a single transient 401/403 during
                    // a proxy or container restart: require two consecutive confirmations.
                    consecutiveUnauthorized += 1
                    if consecutiveUnauthorized < 2 {
                        await self.client?.disconnect()
                        return false
                    }
                    resetInterruption()
                    tokenRefused = true
                    return false
                }
                // Any non-unauthorized error breaks a consecutive-refusal streak.
                consecutiveUnauthorized = 0
                // Try an alternate synced address for the same Hermes install on transport/trust failures.
                if Self.isFailoverError(error),
                   await failoverAddress(knownInstallID: failedInstallID), thisLoad == loadCount {
                    await self.client?.disconnect()
                    guard thisLoad == loadCount else { return false }
                    continue
                }
                return false
            }
            guard thisLoad == loadCount, let readingClient, client === readingClient else { return false }
            // The gateway has answered: a later drop is retried soon, not after a long wait.
            watchWait = 1
            tokenRefused = false
            consecutiveUnauthorized = 0
            failoverAt = nil
            markConnectionReady(readingClient)
            if deviceConnections?.pluginPending == true {
                Task { await self.retryPendingDeviceSources() }
            }
            // A later reading is already on screen: the roster is at least this new.
            if reading < readingShown { return true }
            if changes == changeCount {
                readingShown = reading
                let recovered = interruption != nil
                if recovered {
                    resetInterruption()
                    recoveries += 1
                }
                let previous = Dictionary(self.bots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let changed = Set(bots.filter { bot in
                    guard let chat = bot.chat else { return false }
                    return previous[bot.id]?.chat != chat
                }.map(\.id))
                take(bots, previous: previous, recovering: recovered)
                // A chat changed: a bot at work may have begun to wait on the person. The one
                // showing and any whose chat moved, or every bot where one look costs no more.
                lookForQuestions(of: bots, everyBot: false, including: changed)
                return true
            }
        }
        return false
    }

    /// The latest messages of a bot's chat. A bot that has never chatted has none.
    func messages(for bot: Bot, limit: Int = GatewayClient.chatReadLimit) async throws -> [ChatMessage] {
        guard let chat = bot.chat else { return [] }
        guard let client else { throw GatewayError.notConnected }
        return try await client.chatMessages(sessionID: chat.id, profile: bot.name, limit: limit)
    }

    /// Files bots have handed over, kept while the gateway is the one in use so that a
    /// picture is not fetched again each time its chat is shown.
    private final class KeptFile {
        let file: GatewayClient.File
        /// The reading it was fetched for (`ChatModel.rereads`); 0 for one fetched for no
        /// reading in particular.
        let reading: Int
        init(_ file: GatewayClient.File, reading: Int) {
            self.file = file
            self.reading = reading
        }
    }
    /// Goes up for a file each time what was kept of it is let go, so that a fetch begun
    /// before then, which may bring the old file, does not put it back.
    private var keptSince: [String: Int] = [:]
    private let files = NSCache<NSString, KeptFile>()
    /// Open chats in which pictures may be waiting on the gateway for a message that has
    /// not gone, with the places of those known. Kept here, by open chat, so it outlasts
    /// the chat's screen and a change of gateway: a gateway hands the same open chat back
    /// to whoever opens it again.
    private var waitingPictures: [String: [String]] = [:]

    /// The handing over or taking back of pictures still going on in an open chat. Kept
    /// here for the same reason: the chat's screen may be gone before it ends, and
    /// whoever sends into that chat next waits for it.
    private var pictureWork: [String: Task<Void, Never>] = [:]

    /// Does `work` after whatever is already going on in `chat`.
    func afterPictureWork(in chat: LiveChat, _ work: @escaping @MainActor () async -> Void) {
        let before = pictureWork[chat.sessionID]
        pictureWork[chat.sessionID] = Task {
            await before?.value
            await work()
        }
    }

    /// Returns once nothing is being handed over or taken back in `chat`.
    func pictureWorkEnded(in chat: LiveChat) async {
        while let work = pictureWork[chat.sessionID] {
            await work.value
            if pictureWork[chat.sessionID] == work { pictureWork[chat.sessionID] = nil }
        }
    }

    /// Pictures are about to be handed over for a message in `chat`.
    func picturesMayWait(in chat: LiveChat) { waitingPictures[chat.sessionID, default: []] += [] }
    /// The gateway has this picture, waiting.
    func pictureWaits(at path: String, in chat: LiveChat) { waitingPictures[chat.sessionID, default: []].append(path) }
    /// The places of pictures that may wait in `chat`; nil when none can be.
    func picturesWaiting(in chat: LiveChat) -> [String]? { waitingPictures[chat.sessionID] }
    /// None wait any more: they went with a message, or the gateway said it has none.
    func picturesWent(in chat: LiveChat) {
        waitingPictures[chat.sessionID] = nil
        landLate.remove(chat.sessionID)
    }

    /// Open chats already asked, in this run of the app, whether pictures wait in them.
    private var asked: Set<String> = []
    /// The first time in this run of the app that `chat` is opened, pictures may wait in
    /// it that no note here knows of: left by a run that was quit before taking them back.
    /// The gateway hands the same open chat back for a while after a connection ends, so
    /// it is asked once, by the same means as after a message that did not go.
    func opened(_ chat: LiveChat) {
        if asked.insert(chat.sessionID).inserted { picturesMayWait(in: chat) }
    }

    /// Open chats where a picture went to the gateway with no answer back yet: noted
    /// before it goes, and kept on disk, so that the connection going, the wait being
    /// given up on, or the app being quit leaves it noted. The gateway may still be
    /// queuing it after any count it gives, so a count of none settles nothing here:
    /// only closing the open chat does.
    private var landLate: Set<String> { didSet { store.setPicturesMayLandLate(landLate) } }
    func pictureGoes(in chat: LiveChat) {
        landLate.insert(chat.sessionID)
        picturesMayWait(in: chat)
    }
    /// The gateway answered about the picture, so it has done what it will with it.
    func pictureAnswered(in chat: LiveChat) { landLate.remove(chat.sessionID) }
    func picturesMayLandLate(in chat: LiveChat) -> Bool { landLate.contains(chat.sessionID) }

    /// The names what is kept goes by, for each bot, so that one bot's can be let go.
    private var keptFiles: [String: Set<String>] = [:]

    /// Drops kept files cached under an owner key.
    func answered(forKey keyOwner: String) {
        for key in keptFiles[keyOwner] ?? [] { files.removeObject(forKey: key as NSString) }
        keptFiles[keyOwner] = nil
    }

    /// A bot has answered. It may have written again to a file it handed over before, so
    /// what was kept of its files is let go: the next look at one fetches it afresh.
    func answered(_ bot: Bot) {
        answered(forKey: bot.name)
    }

    /// Lets go of what was kept of these files of a bot's, so the next look at one fetches it afresh.
    func forget(_ paths: Set<String>, of bot: Bot) {
        forget(paths, of: ChatTarget(bot))
    }

    func forget(_ paths: Set<String>, of target: ChatTarget) {
        for path in paths { letGo("\(target.key)\n\(path)", of: target) }
    }

    private func letGo(_ key: String, of target: ChatTarget) {
        files.removeObject(forKey: key as NSString)
        keptFiles[target.key]?.remove(key)
        keptSince[key, default: 0] += 1
    }

    /// How many fetches are running, and who is waiting for one to end: a chat full of
    /// pictures does not ask the gateway for all of them at once.
    private var fetchesRunning = 0
    private var fetchesWaiting: [(id: UUID, turn: CheckedContinuation<Bool, Never>)] = []
    /// Goes up whenever what was fetched stops being good for whoever asked: the gateway
    /// is left, or a bot is forgotten. A fetch begun before then hands nothing back.
    private var filesEpoch = 0
    /// Which gateway, and which bots on it, a fetch begun now is for. Several fetches made
    /// for one thing (a page and the files beside it) pass it to `file`, so that none of
    /// them goes on once the gateway is left.
    public var filesScope: Int { filesEpoch }

    /// A file a bot handed over in its chat, read from the gateway. Nothing larger than
    /// `limit` bytes is taken. Cancelling the asker stops it, also while it waits its turn.
    /// `reading` asks for the file as it was at that reading or later (`ChatModel.rereads`,
    /// for a file the bot may have written again): what was kept from an earlier one is let
    /// go and the file fetched afresh, once, for every asker of that reading.
    public func file(at path: String, from bot: Bot, limit: Int = 30_000_000, within scope: Int? = nil, reading: Int = 0) async throws -> GatewayClient.File {
        try await file(at: path, from: ChatTarget(bot), limit: limit, within: scope, reading: reading)
    }

    public func file(at path: String, from target: ChatTarget, limit: Int = 30_000_000, within scope: Int? = nil, reading: Int = 0) async throws -> GatewayClient.File {
        guard scope == nil || scope == filesEpoch else { throw GatewayError.notConnected }
        let key = "\(target.key)\n\(path)" as NSString
        if let kept = files.object(forKey: key), kept.reading < reading { letGo(key as String, of: target) }
        if let kept = files.object(forKey: key) {
            guard kept.file.data.count <= limit else { throw GatewayError.rejected(code: 413, message: "This file is too large to show here.") }
            return kept.file
        }
        let since = keptSince[key as String] ?? 0
        guard let client else { throw GatewayError.notConnected }
        let epoch = scope ?? filesEpoch
        try await takeATurn()
        defer { endATurn() }
        // No longer wanted, or no longer for this gateway, by the time its turn came.
        try Task.checkCancellation()
        guard self.client === client, epoch == filesEpoch else { throw GatewayError.notConnected }
        // Fetched meanwhile by another asker, for this reading or a later one.
        if let kept = files.object(forKey: key), kept.reading >= reading, kept.file.data.count <= limit { return kept.file }
        let file = try await client.file(at: path, forBot: target.profile, inChat: target.storedChat?.id, limit: limit)
        // Still the same gateway and the same target: what one gave is neither kept nor
        // handed on for another.
        guard self.client === client, epoch == filesEpoch else { throw GatewayError.notConnected }
        // Kept only if nothing let go of the file since this fetch began: it may be the old one.
        if keptSince[key as String] ?? 0 == since {
            files.setObject(KeptFile(file, reading: reading), forKey: key, cost: file.data.count)
            keptFiles[target.key, default: []].insert(key as String)
        }
        return file
    }

    /// Waits until fewer than two fetches are running. A waiter that is cancelled gives
    /// up its place at once, so what has scrolled out of sight is not fetched ahead of
    /// what is wanted now.
    private func takeATurn() async throws {
        if fetchesRunning < 2 {
            fetchesRunning += 1
            return
        }
        let id = UUID()
        let got = await withTaskCancellationHandler {
            await withCheckedContinuation { (turn: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled { return turn.resume(returning: false) }
                fetchesWaiting.append((id, turn))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.giveUpTurn(id) }
        }
        // Handed a turn that it then holds, or told it has none.
        if !got { throw CancellationError() }
    }

    private func giveUpTurn(_ id: UUID) {
        guard let at = fetchesWaiting.firstIndex(where: { $0.id == id }) else { return }
        fetchesWaiting.remove(at: at).turn.resume(returning: false)
    }

    private func endATurn() {
        // The turn passes straight to whoever is next, or is given back.
        if fetchesWaiting.isEmpty { fetchesRunning -= 1 } else { fetchesWaiting.removeFirst().turn.resume(returning: true) }
    }

    /// Setup is what is wanted: there is no gateway.
    func needSetup() {
        phase = .needsSetup
        findSavedConnections()
    }

    /// What a sign-in that has ended is said to be.
    private var signInEnded: String { keepsSynced ? GatewayProblem.signInEndedAsking : GatewayProblem.signInEnded }

    /// Something from iCloud is being taken up, and the gateway was left, or another came to
    /// be in use, meanwhile.
    private func isCalledOff(_ taking: TakingUp?) -> Bool { taking != nil && taking?.load != loadCount }

    private func disconnected(_ trial: GatewayClient, saying why: SavedGatewayKeeper.CalledOff = .disconnected) async -> SetUpFailure {
        await trial.disconnect()
        return SetUpFailure(text: why == .removed ? Self.takenOut : "Disconnected.")
    }

    /// A gateway was connected to from setup.
    private func becameTheOneInUse() {
        store.setLeftSynced(false)
        showNickname()
        shareSaved()
    }

    func cannotReach() { phase = .failed(GatewayProblem.text(for: GatewayError.notConnected)) }

    /// Connects if needed and reads the roster. Also the retry after a failure.
    public func load() async {
        await performLoad(confirmingUnauthorized: false, preservingFailoverCooldown: false)
    }

    private func performLoad(confirmingUnauthorized: Bool, preservingFailoverCooldown: Bool) async {
        if isTakingSynced {
            await takeSynced()
            return
        }
        resetInterruption()
        retryableLaunch = false
        retrying = false
        if !confirmingUnauthorized && !preservingFailoverCooldown {
            failingOver?.cancel()
            failingOver = nil
            failoverAt = nil
        }
        macLink.reset(preserveBrowser: true)
        resumablePhoneTurns.removeAll()
        deviceConnections?.deactivate()
        deviceConnections = nil
        TelemetryModel.shared.resetGatewayVersion()
        loadCount += 1
        changingRoutines.removeAll()
        routineRevisions.removeAll()
        routineTitles.removeAll()
        let thisLoad = loadCount
        approvalsStateChanged(because: "The roster was reloaded since this was read.", interrupting: true)
        // Readings waiting to be noted belonged to the load before; left in place they
        // would stand in the way of every later one for their bot.
        for save in readSaves.values { save.cancel() }
        readSaves = [:]
        mainNotesSaving?.cancel()
        mainNotesSaving = nil
        // So are pins and marks still being asked: what the gateway holds is shown.
        pinning = [:]
        marking = [:]
        readAsked = [:]
        unclearable = [:]
        // Nothing to load from: stay on setup, without a flash of the empty main window.
        if client == nil, given == nil, !store.hasGateway {
            phase = .needsSetup
            findSavedConnections()
            return
        }
        phase = .loading
        tokenRefused = false
        consecutiveUnauthorized = 0
        couldNotSignIn = false
        var used: GatewayClient?
        do {
            let client = try await connectedClient(for: thisLoad)
            used = client
            // Some gateways process socket requests serially. List the bots
            // first so a slow provider check cannot block the roster.
            let bots = try await client.listBots()
            guard thisLoad == loadCount else { return }
            take(bots)
            groupState.keepsShowing = true
            if selected == nil { selectedID = bots.first?.id }
            groupState.keepsShowing = false
            phase = .loaded
            signInAsked = nil
            watchWait = 1
            // The gateway took the token this time, whatever it said to a try before.
            tokenRefused = false
            consecutiveUnauthorized = 0
            failoverAt = nil
            markConnectionReady(client)
            shareSaved()
            // Watched for this load, also when the connection was already there: the watch
            // of the load before it has stood down.
            watch(client, in: thisLoad)
            await onGatewayConnected(client: client, load: thisLoad)
        } catch is CancellationError {
            // The window went away mid-load. Nothing is wrong with the gateway.
        } catch is GatewayProblem.NotSetUp {
            guard thisLoad == loadCount else { return }
            phase = .needsSetup
            findSavedConnections()
        } catch {
            guard thisLoad == loadCount else {
                // Overtaken: leave the newer load's connection alone, close only our own.
                if used !== client { await used?.disconnect() }
                return
            }
            settleProviderQuestion()
            let failedInstallID = await used?.installID
            if client === used {
                client = nil
                // Its helper goes with it; the next try makes another.
                #if os(macOS)
                if let helper = local {
                    local = nil
                    Task { await helper.stop() }
                }
                #endif
            }
            watching?.cancel()
            watching = nil
            if case GatewayError.unauthorized = error { tokenRefused = true }
            if tokenRefused, await letBackIn() {
                await used?.disconnect()
                guard thisLoad == loadCount else { return }
                return await performLoad(confirmingUnauthorized: false, preservingFailoverCooldown: preservingFailoverCooldown)
            }
            if (tokenRefused || Self.isFailoverError(error)),
               await failoverAddress(knownInstallID: failedInstallID) {
                await used?.disconnect()
                guard thisLoad == loadCount else { return }
                return await performLoad(confirmingUnauthorized: false, preservingFailoverCooldown: true)
            }
            // Don't permanently latch tokenRefused on a single cold-launch 401/403 during a proxy
            // or container restart: confirm once on a fresh connection before failing permanently.
            if tokenRefused, !confirmingUnauthorized, !isSignedIn, !store.isThisMac {
                await used?.disconnect()
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, thisLoad == loadCount else { return }
                return await performLoad(confirmingUnauthorized: true, preservingFailoverCooldown: preservingFailoverCooldown)
            }
            guard thisLoad == loadCount else {
                await used?.disconnect()
                return
            }
            switch error {
            case GatewayError.connectionLost, GatewayError.notConnected, GatewayError.timedOut,
                 is URLError, is GatewayProblem.KeychainLocked:
                retryableLaunch = !tokenRefused
            default: break
            }
            if case GatewayError.unauthorized = error, given == nil, store.isThisMac {
                // There is no token to have been wrong.
                phase = .failed(GatewayProblem.thisMacRefused)
            } else if case GatewayError.unauthorized = error, isSignedIn {
                phase = .failed(signInEnded)
            } else {
                phase = .failed(GatewayProblem.text(for: error))
            }
            await used?.disconnect()
        }
    }

    /// The making of a connection now under way, so that two askers share the one made.
    private var connecting: (load: Int, task: Task<GatewayClient, any Error>)?

    private func connectedClient(for thisLoad: Int) async throws -> GatewayClient {
        // Asked of the connection in use as it is once the answer is in: another may have
        // taken its place while this one was being asked whether it had dropped.
        while let current = client {
            if await current.isConnected {
                guard thisLoad == loadCount else { throw CancellationError() }
                guard client === current else { continue }
                beginProviderQuestion(load: thisLoad)
                return current
            }
            if client === current { break }
        }
        if let connecting, connecting.load == thisLoad {
            let shared = try await connecting.task.value
            beginProviderQuestion(load: thisLoad)
            return shared
        }
        // A task of its own: whoever asked first may be cancelled, and the connection made
        // is still everyone's.
        let task = Task { try await makeClient(for: thisLoad) }
        connecting = (thisLoad, task)
        defer { if connecting?.task == task { connecting = nil } }
        let made = try await task.value
        beginProviderQuestion(load: thisLoad)
        return made
    }

    private func makeClient(for thisLoad: Int) async throws -> GatewayClient {
        let gateway: SavedGateway
        // A disconnect still clearing what was saved finishes first: read before it, the
        // gateway just left would be connected to again.
        if given == nil { await clearing?.value }
        if let given {
            gateway = given
        } else if store.isThisMac {
            #if os(macOS)
            return try await makeLocalClient(for: thisLoad)
            #else
            throw GatewayProblem.ThisMacNotRunning()
            #endif
        } else {
            // Off the main thread (the Keychain may stop to ask the person's leave), and
            // read together with the count of changes, in the one place changes are made:
            // what is read and its count can then never belong to different gateways.
            let (saved, generation) = await keeper.read()
            // Overtaken while the Keychain was being asked: what it said is no longer wanted.
            guard thisLoad == loadCount else { throw CancellationError() }
            switch saved {
            case .gateway(let saved): gateway = saved
            case .nothing, .thisMac: throw GatewayProblem.NotSetUp()
            case .signedIn(let saved): return try await makeSignedInClient(saved, generation: generation, for: thisLoad)
            case .unreadable(let address):
                // Still shown, so the person can see which gateway it is and disconnect from it.
                gatewayAddress = GatewayEndpoint(address)?.label ?? address
                throw GatewayProblem.TokenUnreadable()
            case .locked(let address):
                gatewayAddress = GatewayEndpoint(address)?.label ?? address
                throw GatewayProblem.KeychainLocked()
            }
        }
        guard thisLoad == loadCount else { throw CancellationError() }
        guard let endpoint = GatewayEndpoint(gateway.address) else { throw GatewayProblem.BadAddress() }
        let token = gateway.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw GatewayProblem.NotSetUp() }
        gatewayAddress = endpoint.label
        // Where a name leads changes with the network this Mac is on. One given by hand,
        // for development, is taken as it stands.
        if given == nil {
            switch await GatewayProbe.trust(of: endpoint) {
            case .trusted: break
            case .unresolved: throw GatewayError.notConnected
            case .notPrivate: throw GatewayProblem.NoLongerPrivate()
            }
            guard thisLoad == loadCount else { throw CancellationError() }
        }
        let client = GatewayClient(endpoint: endpoint, token: token)
        await client.connect()
        guard thisLoad == loadCount else {
            await client.disconnect()
            throw CancellationError()
        }
        self.client = client
        watch(client, in: thisLoad)
        return client
    }

    /// How long the watch waits before trying a dropped connection again. It grows with
    /// each try and goes back to the start once the gateway has answered.
    private var watchWait = 1.0
    /// The gateway no longer takes the token, so the watch has stopped trying.
    var tokenRefused = false
    /// A reading of the roster asked for by the watch is under way (scoped to its load), and
    /// whether another was asked for meanwhile within that load.
    private var refreshing: (load: Int, task: Task<Void, Never>)?
    private var refreshWantedIn: Int?

    /// Reads the roster again on the watch's behalf, in a task of its own, so that nothing
    /// done to the watch can cut a reading short. Asks made while one is under way for the
    /// same load are answered by one more reading after it.
    private func refreshSoon() {
        let thisLoad = loadCount
        if refreshing?.load == thisLoad {
            refreshWantedIn = thisLoad
            return
        }
        let task = Task {
            repeat {
                if refreshWantedIn == thisLoad { refreshWantedIn = nil }
                async let botsDone: Bool = refreshBots()
                async let chatsDone: Bool = refreshRegularChats()
                _ = await (botsDone, chatsDone)
            } while refreshWantedIn == thisLoad && loadCount == thisLoad
            if refreshing?.load == thisLoad { refreshing = nil }
        }
        refreshing = (thisLoad, task)
    }

    /// Hears the gateway say that some chat has changed, and reads the roster again: this is
    /// how a bot that speaks unasked, or is spoken to from elsewhere, shows up here. Every
    /// connection that becomes the one in use is watched, and only that one. If it drops,
    /// the roster is read again, which makes a new connection with a watch of its own: at
    /// first soon and then less often, and not at all once the token is refused.
    private func watch(_ client: GatewayClient, in thisLoad: Int) {
        // A connection taken over by another: its questions can no longer be answered on it,
        // whether or not its own watch got to say so before it was replaced.
        // Bot lists heard are kept for the connection in use only: a connection let go of may
        // have its identity taken by the next (Sol, round 6).
        if watchedClient !== client {
            approvalsListings = []
            approvalsListingsLost = [:]
        }
        if let previous = watchedClient, previous !== client {
            interrupted(in: thisLoad)
            questionsLost(on: previous)
            approvalsConnectionChanged(replacedBy: client, lost: previous)
        } else {
            approvalsConnectionChanged(replacedBy: client)
        }
        watchedClient = client
        isWatchedClientAlive = true
        watching?.cancel()
        watching = Task { [weak self, client] in
            // Any bot list this connection hears from here on withdraws a shown claim about
            // every bot that it contradicts, even one confirmed in the moment it came (Sol, round 4).
            await client.hearBotListings { [weak self, weak client] number, names in
                Task { @MainActor in
                    guard let self, let client else { return }
                    self.approvalsHeard(number, names, on: client)
                }
            }
            let events = await client.events()
            // This app puts the bots' questions to the person, and answers the rest itself.
            await client.answerQuestions()
            self?.askAgain(on: client, in: thisLoad)
            // And any bot already waiting on the person, as when the app has just started.
            if let self {
                self.lookForQuestions(of: self.bots)
                // And the regular chats, once listed for this load: one asked in while the
                // connection was away sent its question to nobody, and a chat that waits says
                // nothing more, so no later change would bring the list to be read again.
                if self.regularState.activeLoadCount == thisLoad {
                    switch self.regularState.phase {
                    case .loaded, .failed: Task { _ = await self.refreshRegularChats() }
                    default: break
                    }
                }
                // And the group chats: what was said while the connection was away.
                // One whose first asking about groups never settled is asked again.
                if self.groupState.phase == .unknown { self.loadGroups(on: client) } else { self.refreshGroups(everything: true) }
            }
            for await event in events {
                guard let self, !Task.isCancelled, thisLoad == self.loadCount else { return }
                if event.type == "sessions.changed" {
                    self.refreshSoon()
                } else if event.type == "groups.changed" {
                    var ids: [String] = []
                    if case .array(let rooms)? = event.payload["room_ids"] { ids = rooms.compactMap(\.stringValue) }
                    self.groupsChanged(ids)
                } else if let question = BotQuestion(event) {
                    self.asked(question, on: client)
                } else if event.type == "connection.update", let update = ConnectionRequest(payload: event.payload) {
                    // An account's card (Hermes's Connectors page) is no chat's.
                    let owner = event.payload["owner"]
                    if owner?["type"]?.stringValue != "account" {
                        self.connectionChanged(update, inSession: event.sessionID ?? owner?["session_id"]?.stringValue, on: client)
                    }
                } else if let ended = BotQuestion.ended(by: event) {
                    self.questionEnded(ended.id, inSession: event.sessionID, on: client, reason: ended.reason)
                } else if event.type == "message.complete", let session = event.sessionID, client === self.client {
                    self.turnEnded(inSession: session, on: client)
                }
            }
            // Only when the connection really went: a watch replaced by another ends here too.
            if let self, !Task.isCancelled, thisLoad == self.loadCount {
                if self.watchedClient === client {
                    self.isWatchedClientAlive = false
                    self.interrupted(in: thisLoad)
                }
                self.questionsLost(on: client)
                self.approvalsConnectionChanged(lost: client)
            }
            while !Task.isCancelled {
                guard let self, thisLoad == self.loadCount, self.client != nil, !self.tokenRefused else { return }
                let wait = self.watchWait
                self.watchWait = min(wait * 2, 30)
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, thisLoad == self.loadCount, self.client != nil, !self.tokenRefused else { return }
                // In a task of its own: making the connection ends this watch for the new one.
                _ = await Task { await self.refreshBots() }.value
            }
        }
    }

    /// Tries a gateway the person typed in and, if it answers with its bots, saves it and
    /// starts using it. Returns what went wrong, or nil when it is now the gateway in use.
    func setUp(address: String, token: String) async -> String? {
        await connect(address: address, token: token)?.text
    }

    /// Why a gateway could not be set up.
    public struct SetUpFailure: Equatable {
        public let text: String
        /// The gateway answered and would not take the token: the address is right, and
        /// another token is what is needed.
        public var tokenRefused = false
    }

    #if os(macOS)
    /// Connects to Hermes on this Mac for a load: a fresh helper each time, since the
    /// gateway may have restarted on another port since the last one.
    private func makeLocalClient(for thisLoad: Int) async throws -> GatewayClient {
        gatewayAddress = "This Mac"
        guard let hermesCommand else { throw GatewayProblem.ThisMacNotRunning() }
        let helper = LocalHermes(command: hermesCommand)
        pendingLocals.append(helper)
        defer { noLongerPending(helper) }
        guard let endpoint = try? await helper.endpoint() else {
            await helper.stop()
            guard thisLoad == loadCount else { throw CancellationError() }
            throw GatewayProblem.ThisMacNotRunning()
        }
        guard thisLoad == loadCount else {
            await helper.stop()
            throw CancellationError()
        }
        let client = GatewayClient(endpoint: endpoint, credential: .tickets(helper))
        await client.connect()
        guard thisLoad == loadCount else {
            await client.disconnect()
            await helper.stop()
            throw CancellationError()
        }
        // Kept only now that its connection is the one in use: an overtaken one's helper
        // was ended just above.
        if let old = local { Task { await old.stop() } }
        local = helper
        self.client = client
        watch(client, in: thisLoad)
        return client
    }

    /// Connects to Hermes running on this Mac, with nothing to type and no token.
    public func connectToThisMac(cancelled: (() -> Bool)? = nil) async -> SetUpFailure? {
        guard let hermesCommand else { return SetUpFailure(text: GatewayProblem.text(for: GatewayProblem.ThisMacNotRunning())) }
        var ensureFailed = false
        if !thisMacIsRunning {
            observeTermination()
            let ensuring = Task { await LocalHermes.ensureGateway(command: hermesCommand) }
            gatewayEnsuring = ensuring
            let ensured = await ensuring.value
            if gatewayEnsuring == ensuring { gatewayEnsuring = nil }
            if ensured {
                thisMacIsRunning = true
            } else {
                ensureFailed = true
            }
        }
        if cancelled?() == true { return SetUpFailure(text: "Disconnected.") }
        let helper = LocalHermes(command: hermesCommand)
        pendingLocals.append(helper)
        defer { noLongerPending(helper) }
        guard let endpoint = try? await helper.endpoint() else {
            await helper.stop()
            thisMacIsRunning = false
            return SetUpFailure(text: ensureFailed ? "Hermes on this Mac did not start." : GatewayProblem.text(for: GatewayProblem.ThisMacNotRunning()))
        }
        let trial = GatewayClient(endpoint: endpoint, credential: .tickets(helper))
        await trial.connect()
        let bots: [Bot]
        do {
            bots = try await trial.listBots()
        } catch {
            await trial.disconnect()
            await helper.stop()
            if case GatewayError.unauthorized = error { return SetUpFailure(text: GatewayProblem.thisMacRefused) }
            return SetUpFailure(text: GatewayProblem.text(for: error))
        }
        await beforeSavingThisMac?()
        // A disconnect still clearing the Keychain must finish first, as for a token.
        await clearing?.value
        // Disconnected while this was being made: it is not what the person wants now,
        // and nothing is saved for it. Its helper was ended with the old gateway.
        func wasCalledOff() -> Bool { !pendingLocals.contains { $0 === helper } }
        guard !wasCalledOff() else {
            await trial.disconnect()
            return SetUpFailure(text: "Disconnected.")
        }
        if cancelled?() == true {
            await trial.disconnect()
            await helper.stop()
            return SetUpFailure(text: "Disconnected.")
        }
        guard let saved = try? await keeper.saveThisMac() else {
            await trial.disconnect()
            await helper.stop()
            return SetUpFailure(text: "Couldn't remove the last server's token from the Keychain, so nothing was changed.")
        }
        // Or while it was being saved: what was just saved is taken back, once the
        // disconnect's own clearing is done, so that neither undoes the other.
        guard !wasCalledOff() else {
            await clearing?.value
            await keeper.undoThisMac(saved)
            await trial.disconnect()
            return SetUpFailure(text: "Disconnected.")
        }
        if cancelled?() == true {
            await keeper.undoThisMac(saved)
            await trial.disconnect()
            await helper.stop()
            return SetUpFailure(text: "Disconnected.")
        }
        // Proven, and about to be the one in use: no longer one to end with the old gateway.
        noLongerPending(helper)
        let old = forgetConnection()
        local = helper
        client = trial
        gatewayAddress = "This Mac"
        beginProviderQuestion(load: loadCount)
        take(bots)
        selectedID = bots.first?.id
        setupNotice = nil
        phase = .loaded
        markConnectionReady(trial)
        watch(trial, in: loadCount)
        await onGatewayConnected(client: trial, load: loadCount)
        await old?.disconnect()
        return nil
    }
    #endif

    /// The same as `setUp`, saying also whether it was the token that was refused.
    /// `taking` is as for `signIn`.
    public func connect(address: String, token: String, taking: TakingUp? = nil) async -> SetUpFailure? {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return SetUpFailure(text: "Enter the gateway's token.") }
        guard let endpoint = GatewayEndpoint(address) else { return SetUpFailure(text: GatewayProblem.text(for: GatewayProblem.BadAddress())) }
        // Asked again at the moment of sending: the look that found this server was a while ago.
        switch await GatewayProbe.trust(of: endpoint) {
        case .trusted: break
        case .unresolved: return SetUpFailure(text: GatewayProblem.text(for: GatewayError.notConnected))
        case .notPrivate: return SetUpFailure(text: GatewayProblem.text(for: GatewayProblem.NoLongerPrivate()))
        }
        let trial = GatewayClient(endpoint: endpoint, token: token)
        await trial.connect()
        let bots: [Bot]
        do {
            bots = try await trial.listBots()
        } catch {
            await trial.disconnect()
            if case GatewayError.unauthorized = error { return SetUpFailure(text: GatewayProblem.text(for: error), tokenRefused: true) }
            return SetUpFailure(text: GatewayProblem.text(for: error))
        }
        do {
            // The address as the app understood it, never as typed: a pasted link can carry
            // a token in its query, and that must not end up in preferences. Off the main
            // thread, as every Keychain call is: it may stop to ask the person's leave.
            let gateway = SavedGateway(address: endpoint.baseURL.absoluteString, token: token)
            // A disconnect still clearing the Keychain would take this gateway's token with it.
            await clearing?.value
            if isCalledOff(taking) { return await disconnected(trial) }
            _ = try await keeper.save(gateway, taking: taking?.generation)
        } catch let why as SavedGatewayKeeper.CalledOff {
            return await disconnected(trial, saying: why)
        } catch {
            await trial.disconnect()
            return SetUpFailure(text: "Couldn't save the token to the Keychain.")
        }
        if isCalledOff(taking) { return await disconnected(trial) }
        // The connection that was just proven is the one to use.
        let old = forgetConnection()
        becameTheOneInUse()
        client = trial
        gatewayAddress = endpoint.label
        beginProviderQuestion(load: loadCount)
        take(bots)
        selectedID = bots.first?.id
        setupNotice = nil
        phase = .loaded
        markConnectionReady(trial)
        watch(trial, in: loadCount)
        await onGatewayConnected(client: trial, load: loadCount)
        await old?.disconnect()
        return nil
    }

    /// How making a bot went.
    public enum NewBot: Equatable {
        case made
        case madeWithoutStarter(id: Bot.ID)
        /// Nothing was made.
        case failed(String)
        /// A bot of this id exists but its name and face are not saved. Trying again saves
        /// them, and is the person's say that the bot is theirs to name.
        case madeButUnnamed(id: String, String)
        /// It is not known whether a bot of this id was made: the gateway did not confirm and
        /// could not be asked. Trying again looks first, and writes nothing without asking.
        case unconfirmed(id: String, String)
    }

    /// A bot is being made. The dialog that asked stays up until it is known how it went:
    /// the gateway cannot be told to stop, and a bot made after its dialog was dismissed
    /// would be one nobody asked to keep.
    public private(set) var isMakingBot = false
    /// This gateway can't make bots, so the way to ask is not offered.
    public private(set) var cannotMakeBots = false

    /// Makes a new bot and selects it. `unnamed` is a bot an earlier try made without
    /// managing to save its name and face: only the saving is done again.
    public func createBot(
        named title: String, look: AvatarLook, finishing unnamed: String? = nil, isConfirmed: Bool = true,
        profile: BotStarter.Profile? = nil
    ) async -> NewBot {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return .failed("Give the bot a name.") }
        guard !isMakingBot else { return .failed("") }
        isMakingBot = true
        defer { isMakingBot = false }
        let thisLoad = loadCount
        // Hermes starts a new bot at its default mode, not the one every bot was last confirmed
        // to have here: that one is written to it too, once it is made (owner's ask, PR 60).
        let carry = approvalsLastEvery.map { (mode: $0, changes: approvalsChangesAsked, chats: approvalsChatChanges) }
        let client: GatewayClient
        do {
            // Made afresh if the connection has dropped, as it is for sending.
            client = try await self.client(in: thisLoad)
        } catch {
            guard thisLoad == loadCount else { return .failed("") }
            let problem = text(for: error)
            guard let unnamed else { return .failed("Couldn't make the bot. \(problem)") }
            return isConfirmed
                ? .madeButUnnamed(id: unnamed, "Couldn't save the bot's name and face. \(problem)")
                : .unconfirmed(id: unnamed, "Couldn't reach the gateway to finish the bot. Try again when it is back.")
        }

        var id = unnamed ?? BotID.make(for: title, taken: Set(bots.map(\.name)))
        var isFinishing = unnamed != nil
        if isFinishing {
            // The bot being finished may never have been made, if its making went unconfirmed.
            // The roster says, once it can be read; until then the id is kept and nothing done.
            guard await refreshBots() else {
                guard thisLoad == loadCount else { return .failed("") }
                let message = "Couldn't reach the gateway to finish the bot. Try again when it is back."
                return isConfirmed ? .madeButUnnamed(id: id, message) : .unconfirmed(id: id, message)
            }
            guard thisLoad == loadCount else { return .failed("") }
            if !bots.contains(where: { $0.id == id }) {
                // It was never made: make it now.
                isFinishing = false
            } else if !isConfirmed {
                // It is there, and may be ours or someone else's. Ask before writing to it.
                return .madeButUnnamed(id: id, Self.isItYours(id))
            }
        }
        if !isFinishing {
            var triesLeft = 2
            making: while true {
                triesLeft -= 1
                do {
                    try await client.createBot(id: id)
                    guard thisLoad == loadCount else { return .failed("") }
                    approvalsStateChanged(because: "The bots on the gateway changed since this was read.")
                    if let carry { carryApprovals(carry.mode, to: id, titled: title, on: client, changes: carry.changes, chats: carry.chats) }
                    break making
                } catch GatewayError.unsupported {
                    cannotMakeBots = true
                    return .failed("This gateway doesn't offer making bots.")
                } catch GatewayError.rejected(let code, let message) where code != 5062 {
                    // Refused, so nothing was made. (5062 is the gateway saying a bot may have
                    // been made all the same; that goes the uncertain way below.) If the id
                    // was taken since the roster was read, that bot is someone else's: pick
                    // another id, once.
                    await refreshBots()
                    guard thisLoad == loadCount else { return .failed("") }
                    if triesLeft > 0, bots.contains(where: { $0.id == id }) {
                        id = BotID.make(for: title, taken: Set(bots.map(\.name)))
                        continue making
                    }
                    return .failed(message.isEmpty ? "The gateway didn't make the bot." : "The gateway didn't make the bot: \(message)")
                } catch {
                    // No answer either way. A bot of that id may be there now, and may be
                    // ours or one someone else made at the same moment: the person decides
                    // before anything is written to it.
                    approvalsStateChanged(because: "The bots on the gateway changed since this was read.")
                    let couldRead = await refreshBots()
                    guard thisLoad == loadCount else { return .failed("") }
                    guard couldRead else {
                        // Not known either way. The id is kept, so that trying again looks
                        // for this bot first and does not make a second beside it.
                        return .unconfirmed(id: id, "The gateway didn't confirm the bot was made. Try again when it is back.")
                    }
                    guard bots.contains(where: { $0.id == id }) else {
                        if case GatewayError.rejected(_, let message) = error, !message.isEmpty {
                            return .failed("The gateway didn't make the bot: \(message)")
                        }
                        return .failed("Couldn't make the bot. \(text(for: error))")
                    }
                    return .madeButUnnamed(id: id, Self.isItYours(id))
                }
            }
        }

        // A bot made earlier whose making went unconfirmed, finished now: given the mode too.
        if isFinishing, let carry { carryApprovals(carry.mode, to: id, titled: title, on: client, changes: carry.changes, chats: carry.chats) }
        guard thisLoad == loadCount else { return .failed("") }
        // Never replace a personality on a retry. A lost creation receipt can
        // leave someone else's bot with the requested id. Confirmation in the
        // existing recovery UI authorizes only the name and face.
        var starter: BotStarter?
        if let profile {
            do {
                if !isFinishing {
                    try await client.savePersonality(description: profile.about, soul: profile.personality, forBot: id)
                    starter = profile.starter
                } else if let existing = bots.first(where: { $0.id == id }),
                          existing.starter == nil || existing.starter == profile.starter,
                          try await client.personality(of: id) == BotPersonality(description: profile.about, soul: profile.personality) {
                    starter = profile.starter
                }
            } catch {
                // The profile already exists. Finish its name and face even on
                // an older gateway that cannot save or verify the personality.
            }
            guard thisLoad == loadCount else { return .failed("") }
        }
        var unsaved = false
        do {
            if case .gone = try await writeNotes(NotesChange(title: title, look: look, starter: starter), forBot: id, in: thisLoad) { unsaved = true }
        } catch { unsaved = true }
        await refreshBots()
        // The gateway was left meanwhile: nothing here is this roster's to show.
        guard thisLoad == loadCount else { return .failed("") }
        guard bots.contains(where: { $0.id == id }) else {
            // The bot was made; it is the list of bots that couldn't be read. Its id is kept,
            // so trying again finishes this bot and does not make a second.
            return .madeButUnnamed(id: id, "The bot was made, but setting it up couldn't be finished.")
        }
        selectedID = id
        if !unsaved, profile != nil, starter == nil { return .madeWithoutStarter(id: id) }
        return unsaved ? .madeButUnnamed(id: id, "The bot was made, but its name and face couldn't be saved.") : .made
    }

    /// Writes `mode` to a bot just made, after any change of every bot's mode already under way,
    /// holding every chat's messages meanwhile. Left alone if a change of every bot's mode, or a
    /// chat `/approvals`, was asked for since, which says for itself what the bots have. A read
    /// that has since confirmed another mode for every bot is followed instead (SWE-2.1 on PR 60). Ends by making a shown mode Not
    /// confirmed, so it is read again rather than claimed: what was shown before is no longer known.
    private func carryApprovals(_ mode: ApprovalMode, to id: String, titled title: String, on client: GatewayClient, changes changesBefore: Int, chats chatsBefore: Int) {
        let thisLoad = loadCount
        let hold = approvalsHold
        hold.count += 1
        let (unwound, done) = AsyncStream<Void>.makeStream()
        let before = approvalsWrites
        approvalsWrites = Task { for await _ in unwound {} }
        let timeout = approvalRequestTimeout
        Task { [weak self] in
            defer {
                done.finish()
                hold.count -= 1
            }
            await before?.value
            guard let self, thisLoad == self.loadCount, changesBefore == self.approvalsChangesAsked,
                  chatsBefore == self.approvalsChatChanges else { return }
            let mode = self.approvalsLastEvery ?? mode
            var given = false
            do { given = try await client.setApprovalMode(mode, of: id, timeout: timeout) == mode } catch {}
            guard thisLoad == self.loadCount else { return }
            if given {
                self.approvalsStateChanged(because: "The bots on the gateway changed since this was read.")
            } else {
                // Kept as the change's note, so it is said whatever is being shown or read just
                // now, until the person asks again or every bot has the mode (GLM on PR 60).
                let failed = "Couldn't give \(title) the same approval mode as the other bots."
                self.approvalsLastEvery = nil
                self.approvalsChangeNote = (mode, failed)
                self.approvalsStateChanged(because: failed)
                // Said after whatever reason is already shown, not in its place.
                if self.approvals == .unconfirmed { self.approvalsProblem = self.withChangeNote(self.approvalsProblem) }
            }
        }
    }

    private static func isItYours(_ id: String) -> String {
        "The gateway didn't confirm, but a bot with the id “\(id)” is there now. If it's the one you were making, Try Again gives it this name and face."
    }

    /// Works out which bots have said something not yet looked at. A bot seen for the first
    /// time with a chat already going, and nothing noted of how far it was read, counts as
    /// read: there is no telling. One seen with nothing said yet is unread at its first word.
    private func refreshUnread() {
        var unread: Set<Bot.ID> = []
        for bot in bots {
            let known = [bot.readThrough, readThrough[bot.id]].compactMap { $0 }.max()
            // Something has been said: counted, or failing a count, there to be previewed.
            guard let chat = bot.chat, let last = chat.lastActive, chat.messageCount > 0 || !chat.preview.isEmpty else {
                // Nothing said yet: read as far as the beginning of time, and noted so.
                if known == nil { readThrough[bot.id] = Date(timeIntervalSince1970: 0) }
                // Until the gateway holds it: a noting cut short by a reload is made again.
                if bot.readThrough == nil { noteRead(bot.id) }
                continue
            }
            guard let known else {
                // Read as far as it went when first seen, and noted on the gateway so that
                // the next launch does not take it for a first sight all over again and
                // count as read whatever was said in between.
                readThrough[bot.id] = last
                noteRead(bot.id)
                continue
            }
            readThrough[bot.id] = known
            // Seen before but not yet noted on the gateway, as when the roster was loaded
            // again before the noting went: it is made again.
            if bot.readThrough == nil { noteRead(bot.id) }
            // The chat on screen in front of the person carries no dot, even for the moment
            // it takes to read in what was just said there. (How far it is read is still
            // only noted once that is on screen; see `readSelected`.)
            if bot.id == selectedID, botIsLookedAt, shownThrough[bot.id] != nil { continue }
            // Both are the gateway's own times for the chat, so later is later. Read as far
            // as Mark as Read went, while the gateway is being told.
            let shown = max(known, readAsked[bot.id]?.value ?? known)
            if last.timeIntervalSince(shown) > 0.01 { unread.insert(bot.id) }
        }
        // Marked unread by the person: a dot whatever has been read, until looked at again.
        for bot in bots where !deleting.contains(bot.id) {
            guard let marked = markedAt(bot) else { continue }
            // Looked at since it was marked: the mark is taken off (or the gateway would not).
            if let turned = turnedTo[bot.id], turned > marked, !cannotEditBots {
                if unclearable[bot.id] != marked { takeOff(marked, from: bot) }
                if unclearable[bot.id] != marked { continue }
            }
            unread.insert(bot.id)
        }
        // Left alone when nothing changed, so the sidebar is not redrawn for nothing.
        if unread != self.unread { self.unread = unread }
    }

    /// The gateway turned out not to keep how far a chat was read, so it is no longer told.
    private var cannotKeepRead = false

    /// How far a bot's chat had been read, here or on another device: what is newer is new.
    public func readMark(of id: Bot.ID) -> Date? {
        [bots.first { $0.id == id }?.readThrough, readThrough[id]].compactMap { $0 }.max()
    }

    /// How far a chat had been read when it was turned to, for the line over what is new in it.
    public func readMarkWhenShown(_ target: ChatTarget) -> ChatModel.ReadMark {
        chats[target.key]?.readMarkWhenTurnedTo ?? readMark(of: target)
    }

    private func readMark(of target: ChatTarget) -> ChatModel.ReadMark {
        switch target.kind {
        case .bot(let bot): readMark(of: bot.id).map { .through($0) } ?? .all
        case .regular(let chat): (regularState.chats.first { $0.id == chat.id } ?? chat).isUnread ? .lastTurn : .all
        case .draft: .all
        }
    }

    /// The chat now showing has just been turned to: how far it had been read is noted before
    /// anything counts it as read. One never shown before has nothing read in yet, and says
    /// for itself when it opens.
    func noteReadMark() {
        guard let target = currentTarget, let chat = chats[target.key] else { return }
        chat.readMarkWhenTurnedTo = readMark(of: target)
    }

    /// The chat showing has been looked at, if the window is in front: it is read as far as
    /// it goes, here at once and on the gateway shortly, so another device knows too.
    private func readSelected() {
        guard botIsLookedAt, let bot = selected, let latest = bot.chat?.lastActive, !deleting.contains(bot.id) else { return }
        // Only as far as is on screen: a turn of ours in progress is, as it happens; anything
        // else once its history has been read in.
        let onScreen = chats[bot.id]?.isWorking == true ? latest : shownThrough[bot.id]
        guard let onScreen else { return }
        let last = min(latest, onScreen)
        // A mark the person put on it stays until the chat is turned to again.
        if latest.timeIntervalSince(last) <= 0.01, markedAt(bot) == nil { unread.remove(bot.id) }
        readThrough[bot.id] = max(readThrough[bot.id] ?? last, last)
        // Already noted on the gateway as read this far, or it keeps nothing from this app.
        guard last > .distantPast, bot.readThrough.map({ last.timeIntervalSince($0) > 0.01 }) ?? true, !cannotEditBots, !cannotKeepRead else { return }
        noteRead(bot.id)
    }

    /// Notes on the gateway, in a moment, how far a bot's chat is read here. A reply arriving
    /// moves that many times in a few seconds; the one saving already waiting covers them,
    /// taking how far the chat is read when it goes.
    private func noteRead(_ id: Bot.ID) {
        guard readSaves[id] == nil, !cannotEditBots, !cannotKeepRead, !deleting.contains(id) else { return }
        let thisLoad = loadCount
        readSaves[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, thisLoad == self.loadCount else { return }
            self.readSaves[id] = nil
            // Found out meanwhile that it is not kept, or the bot is on its way out.
            guard !self.cannotEditBots, !self.cannotKeepRead, !self.deleting.contains(id), let read = self.readThrough[id] else { return }
            let earlier = self.saving[id]
            let save = Task { [weak self] () -> Saved? in
                _ = await earlier?.value
                // The save ahead of this one may be how it was found out that none is kept.
                guard let self, !self.cannotKeepRead, !self.deleting.contains(id) else { return nil }
                let saved = await self.save(NotesChange(read: read), forBot: id, in: thisLoad)
                // Refused, not merely out of reach: asking again each time a chat is read
                // would be asking for ever. Known before the next save in line begins.
                if case .refused = saved, thisLoad == self.loadCount { self.cannotKeepRead = true }
                return saved
            }
            self.saving[id] = Task { await save.value?.problem }
            _ = await save.value
        }
    }

    /// The chat showing has just been turned to, or the app brought to the front with it
    /// showing: noted, and a mark made before now is taken off. Not on every reading of the
    /// roster, so a bot marked while it is showing keeps its dot until it is looked at again;
    /// and a mark made on another device and heard of later is taken off if this one has
    /// looked since.
    func lookedAgainFromModeSwitch() {
        noteReadMark()
        // The bot's chat comes into sight, or goes out of it: its dot follows, and what was
        // said in it meanwhile is read in.
        refreshUnread()
        regularState.keptUnread = []
        if isLookedAt { catchUpShowing() }
        lookedAgain()
    }

    private func lookedAgain() {
        guard isLookedAt else { return }
        if appMode == .chats {
            // What was said in the chat showing while the app was behind is read in first.
            catchUpRegularShowing()
            return
        }
        // A group chat showing in its place, the bot's chat has not been turned to.
        guard let bot = selected, botIsLookedAt else { return }
        turnedTo[bot.id] = .now
        refreshUnread()
    }

    /// Takes off a mark the person has looked past. Not said if it fails: nobody asked.
    private func takeOff(_ marked: Date, from bot: Bot) {
        let id = bot.id
        let thisLoad = loadCount
        marking[id] = ask(nil)
        // Only a mark from before the look: one made since, by another device, stays.
        saveNotes(of: bot, mark: .off(before: turnedTo[id] ?? .now), asked: false) { [weak self] saved in
            // Refused or failed in this load; a reload tries again.
            guard let self, !saved, thisLoad == self.loadCount else { return }
            self.unclearable[id] = marked
        }
    }

    /// Puts a dot on a bot until its chat is next looked at, as the reference's Mark as
    /// Unread does. How far it was read is left alone, never moved back: another device
    /// goes by it. The mark is kept beside it, in our notes on the gateway, as the time it
    /// was made, so every device shows the dot and the first to have looked since takes it off.
    public func markAsUnread(_ bot: Bot) async -> String? {
        guard !cannotEditBots, !deleting.contains(bot.id) else { return nil }
        let now = Date.now
        marking[bot.id] = ask(now)
        refreshUnread()
        return await saveNotes(of: bot, mark: .on(now), asked: true).value
    }

    /// Takes a bot's dot away without looking at its chat: read as far as it has gone, and
    /// any mark taken off. Only ever forward.
    public func markAsRead(_ bot: Bot) async -> String? {
        guard !cannotEditBots, !deleting.contains(bot.id) else { return nil }
        let now = Date.now
        let last = bot.chat?.lastActive
        if let last { readAsked[bot.id] = ask(last) }
        marking[bot.id] = ask(nil)
        refreshUnread()
        // Any mark made before now is taken off, whether or not this device has heard of it:
        // another device may have marked it since the roster was last read here. One made
        // after now stays.
        return await saveNotes(of: bot, read: last, mark: .off(before: now), asked: true).value
    }

    /// Pins a bot to the top of the roster, under the main bot, or unpins it. Kept in our
    /// notes on the gateway, so it is pinned on every device.
    public func pin(_ bot: Bot, _ pinned: Bool) async -> String? {
        guard !cannotEditBots, !deleting.contains(bot.id), !bot.isDefault else { return nil }
        pinning[bot.id] = ask(pinned)
        return await saveNotes(of: bot, pinned: pinned, asked: true).value
    }

    /// A mark put on, at a time, or taken off if it was made before a time: a mark made
    /// since, on another device, is not the one that was looked past.
    enum Mark: Equatable, Codable {
        case on(Date)
        case off(before: Date)

        var time: Date {
            switch self {
            case .on(let at): at
            case .off(let before): before
            }
        }
    }

    /// Puts a mark into our notes as the gateway holds them this moment.
    static func apply(_ mark: Mark, to ours: inout [String: JSONValue]) {
        switch mark {
        case .on(let at): ours["unread"] = .number(at.timeIntervalSince1970)
        case .off(let before):
            if let made = ours["unread"]?.numberValue, made < before.timeIntervalSince1970 { ours["unread"] = nil }
        }
    }

    /// Saves pins, marks and how far a chat is read, after every save to this bot before it.
    /// What was asked here stays shown until the gateway answers, and then what it holds is
    /// shown, whether or not it kept it. `asked` is whether the person asked for this.
    @discardableResult
    private func saveNotes(of bot: Bot, read: Date? = nil, pinned: Bool? = nil, mark: Mark? = nil, asked: Bool, then: (@MainActor (Bool) -> Void)? = nil) -> Task<String?, Never> {
        let thisLoad = loadCount
        let earlier = saving[bot.id]
        let id = bot.id
        // The asks this save answers, by number.
        let pinAsk = pinned == nil ? nil : pinning[id]?.number
        let markAsk = mark == nil ? nil : marking[id]?.number
        let readAsk = read == nil ? nil : readAsked[id]?.number
        let save = Task { [weak self] () -> String? in
            _ = await earlier?.value
            guard let self else { return nil }
            let saved = await self.save(NotesChange(read: read, pinned: pinned, mark: mark), asked: asked, forBot: id, in: thisLoad)
            let kept: Bool = { if case .done = saved { return thisLoad == self.loadCount }; return false }()
            // Read as far as was asked, now the gateway has it; never back.
            if kept, let read { self.readThrough[id] = max(self.readThrough[id] ?? read, read) }
            // Shown now as the gateway has it, unless something was asked since.
            if let pinAsk, self.pinning[id]?.number == pinAsk { self.pinning[id] = nil }
            if let markAsk, self.marking[id]?.number == markAsk { self.marking[id] = nil }
            if let readAsk, self.readAsked[id]?.number == readAsk { self.readAsked[id] = nil }
            then?(kept)
            self.refreshUnread()
            return saved.problem
        }
        saving[id] = save
        return save
    }

    /// How a saving of our notes on a bot went.
    enum Saved {
        case done
        /// No such bot is listed: nothing was written, and there is nothing to say.
        case gone
        /// The gateway answered and would not: not for want of reaching it.
        case refused(String)
        case failed(String)

        var problem: String? {
            switch self {
            case .done, .gone: nil
            case .refused(let text), .failed(let text): text
            }
        }
    }

    /// Saves of what this app keeps about each bot, one at a time per bot: the gateway
    /// replaces our notes whole, so two at once could each undo the other.
    private var saving: [Bot.ID: Task<String?, Never>] = [:]

    /// Changes what this app keeps about a bot: its shown name, its face, or both. Returns
    /// what went wrong, or nil. Only what is being changed is written, on top of the notes
    /// as they are once every earlier change to this bot has been saved.
    public func update(_ bot: Bot, title: String? = nil, look: AvatarLook? = nil) async -> String? {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, title.isEmpty { return "A bot needs a name." }
        // Refused here, not once queued: a change taken before Delete was asked is still
        // saved, so it is there if the gateway then refuses to delete the bot.
        guard !deleting.contains(bot.id) else { return "This bot is being deleted." }
        let thisLoad = loadCount
        let earlier = saving[bot.id]
        let id = bot.id
        let save = Task { [weak self] () -> String? in
            _ = await earlier?.value
            return await self?.save(NotesChange(title: title, look: look), asked: true, forBot: id, in: thisLoad).problem
        }
        saving[id] = save
        return await save.value
    }

    /// Saves a change to our notes on a bot after every save to it before this one.
    func saveInTurn(_ change: NotesChange, forBot id: Bot.ID, in thisLoad: Int) -> Task<Saved, Never> {
        let earlier = saving[id]
        let save = Task { [weak self] () -> Saved in
            _ = await earlier?.value
            return await self?.save(change, forBot: id, in: thisLoad) ?? .gone
        }
        saving[id] = Task { await save.value.problem }
        return save
    }

    /// Saves a change to our notes on a bot. `asked` is whether the person asked for it.
    private func save(_ change: NotesChange, asked: Bool = false, forBot id: Bot.ID, in thisLoad: Int) async -> Saved {
        // Another gateway by now, or a bot that has gone: nothing to save to.
        guard thisLoad == loadCount else { return .done }
        guard bots.contains(where: { $0.id == id }) else { return .gone }
        let asked = asked || change.isNameOrFace
        let ours: JSONValue
        do {
            switch try await writeNotes(change, forBot: id, in: thisLoad) {
            case .held(let notes): ours = notes
            case .gone: return thisLoad == loadCount ? .gone : .done
            }
        } catch GatewayError.unsupported {
            guard thisLoad == loadCount else { return .done }
            // Not a failure: names and faces stop being offered for change, and the person
            // who has just changed one is told why it did not stay. Only when they asked
            // for a change, though: a reading noted behind their back takes nothing away
            // from what the app offers, least of all a name they are in the middle of typing.
            if asked { cannotEditBots = true }
            return .refused(change.isNameOrFace ? "This gateway doesn't keep names and faces from this app." : "This gateway doesn't keep this app's pins and marks.")
        } catch is GatewayClient.NotKept {
            guard thisLoad == loadCount else { return .done }
            // The gateway answered that it did not keep our notes, as against a bot being gone
            // or it not being reached (which is `failed` below, and changes nothing offered).
            // Asked for by the person, it is put away as for a gateway without the method.
            if asked { cannotEditBots = true }
            return .refused(change.isNameOrFace ? "This gateway didn't keep the name or face." : "This gateway didn't keep this app's pins and marks.")
        } catch is GatewayClient.NotesOvertaken {
            guard thisLoad == loadCount else { return .done }
            // Another device's saves got in first every time: the gateway keeps notes well enough.
            return .failed("Couldn't save that.")
        } catch {
            guard thisLoad == loadCount else { return .done }
            // Not reached, timed out, or refused for another reason: nothing to put away.
            return .failed("Couldn't save that. \(text(for: error))")
        }
        guard thisLoad == loadCount else { return .done }
        // Shown from what was saved, whether or not the roster can be read again just now.
        if let index = bots.firstIndex(where: { $0.id == id }) {
            changeCount += 1
            bots[index] = bots[index].keeping(ours)
            looks[id] = bots[index].look
            if bots[index].isDefault { mainNotesRead() }
        }
        return .done
    }

    /// What our notes on a bot are, once a change to them is made.
    private enum Written {
        case held(JSONValue)
        /// The bot or bookmark is no longer there.
        case gone
    }

    /// How many times a save is tried that another device's save keeps getting ahead of.
    static let notesTries = 5

    /// The one way our notes on a bot are written. The change is put on top of the notes as
    /// the gateway holds them this moment, not as last read here: another device may have
    /// renamed the bot or read further since, and the gateway replaces our notes whole, so what
    /// is not sent back is lost. They are saved only if they still stand as just read
    /// (`Bot.notesRevision`), and if another device got in between they are read again and the
    /// change put on those. A gateway from before revisions saves them regardless. Nothing is
    /// written where they cannot be read, or where the change is already so.
    private func writeNotes(_ change: NotesChange, forBot id: Bot.ID, in thisLoad: Int) async throws -> Written {
        for attempt in 0..<Self.notesTries {
            // A moment apart, and not the same moment on two devices.
            if attempt > 0 { try await Task.sleep(for: .milliseconds(Int.random(in: 50...150) * attempt)) }
            let client = try await client(in: thisLoad)
            let listed = try await client.listBots()
            guard let held = listed.first(where: { $0.id == id }),
                  change.spaceMove == nil || held.isDefault else { return .gone }
            guard thisLoad == loadCount else { throw CancellationError() }
            var ours: [String: JSONValue] = [:]
            if case .object(let current)? = held.uiMeta["hermes-bot"] { ours = current }
            let before = ours
            guard change.apply(to: &ours, bots: listed) else { return .gone }
            if ours == before { return .held(.object(ours)) }
            do {
                try await client.saveMeta(.object(ours), forBot: id, at: held.notesRevision)
                return .held(.object(ours))
            } catch is GatewayClient.NotesOvertaken {
                continue
            }
        }
        throw GatewayClient.NotesOvertaken()
    }

    /// A bot's description and soul, for showing and changing. Nil when they can't be read:
    /// the card is then left out.
    public func personality(of bot: Bot) async -> BotPersonality? {
        guard let client = try? await liveClient() else { return nil }
        return try? await client.personality(of: bot.name)
    }

    /// How a change to a bot's description or soul went.
    public struct PersonalitySave: Equatable, Sendable {
        /// The gateway has it.
        public let saved: Bool
        /// What to tell the person, if anything: why it was not saved, or a word about when
        /// it takes effect.
        public let said: String?
    }

    /// Changes a bot's description, its soul, or both; nil leaves one as it is. These are
    /// Hermes's own, not in our notes, but saved in the same line as them, so the latest
    /// change asked for is the one that stays. Taken in hand before this returns, so a
    /// message sent the moment after a new soul is saved waits for it (`personalitySettled`).
    public func update(_ bot: Bot, description: String? = nil, soul: String? = nil) -> Task<PersonalitySave, Never> {
        guard !deleting.contains(bot.id) else { return Task { PersonalitySave(saved: false, said: "This bot is being deleted.") } }
        let thisLoad = loadCount
        let earlier = saving[bot.id]
        let id = bot.id
        let save = Task { [weak self] () -> PersonalitySave in
            _ = await earlier?.value
            return await self?.savePersonality(description: description, soul: soul, forBot: id, in: thisLoad)
                ?? PersonalitySave(saved: true, said: nil)
        }
        // The next save to this bot waits for this one, and so does its next message if
        // this changes how it talks.
        let settled = Task { await save.value.saved ? nil : save.value.said }
        saving[id] = settled
        if soul != nil {
            soulSaves += 1
            soulSaving[id] = (soulSaves, settled)
        }
        return save
    }

    /// The last soul save asked for on each bot, with the asking of its chat to take it up,
    /// and a count telling one save from the next.
    private var soulSaving: [Bot.ID: (count: Int, task: Task<String?, Never>)] = [:]
    private var soulSaves = 0

    /// Which soul save was last asked for on a bot, so one asked for after can be noticed.
    func lastSoulSave(for bot: Bot) -> Int? { soulSaving[bot.id]?.count }

    /// Waits for every new soul being saved to a bot, so its next turn has the last
    /// and it is not read as it was.
    public func personalitySettled(for bot: Bot) async {
        while let (count, task) = soulSaving[bot.id] {
            _ = await task.value
            // Another may have been asked for meanwhile.
            if soulSaving[bot.id]?.count == count { return }
        }
    }

    /// Chats this app started, by bot, by their stored id, until the roster is read with
    /// them in it. A save of a soul must not take a bot the roster knows no chat for as one
    /// with nothing to refresh: its chat may be one just started here, whose agent is warm.
    private var startedChats: [Bot.ID: String] = [:]

    /// This app started a bot's chat.
    func started(_ chat: LiveChat, for bot: Bot) {
        if let stored = chat.storedID { startedChats[bot.id] = stored }
    }

    /// The person let go of the soul that failed to save.
    public func discardUnsavedSoul(for bot: Bot) { unsavedSouls[bot.id] = nil }

    /// Souls whose save failed, by bot, so a pane opened again offers them back.
    public private(set) var unsavedSouls: [Bot.ID: String] = [:]

    private func savePersonality(description: String?, soul: String?, forBot id: Bot.ID, in thisLoad: Int) async -> PersonalitySave {
        // A bot that has gone, or another gateway by now: nothing to save to.
        guard thisLoad == loadCount, let bot = bots.first(where: { $0.id == id }) else { return PersonalitySave(saved: true, said: nil) }
        let client: GatewayClient
        do {
            client = try await self.client(in: thisLoad)
            try await client.savePersonality(description: description, soul: soul, forBot: bot.name)
        } catch GatewayError.unsupported {
            guard thisLoad == loadCount else { return PersonalitySave(saved: true, said: nil) }
            cannotEditBots = true
            // Nothing to offer back: it can't be saved here.
            unsavedSouls[id] = nil
            return PersonalitySave(saved: false, said: "This gateway doesn't let this app change bots.")
        } catch {
            guard thisLoad == loadCount else { return PersonalitySave(saved: true, said: nil) }
            if let soul { unsavedSouls[id] = soul }
            return PersonalitySave(saved: false, said: "Couldn't save that. \(text(for: error))")
        }
        guard thisLoad == loadCount else { return PersonalitySave(saved: true, said: nil) }
        if soul != nil { unsavedSouls[id] = nil }
        if let description, let index = bots.firstIndex(where: { $0.id == id }) {
            changeCount += 1
            bots[index] = bots[index].describing(description.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // A chat carries on with the soul it began with, so the model's cache stays warm,
        // until it is told to build its instructions afresh. A bot with no chat yet begins
        // with the new one.
        if soul != nil, let chat = bots.first(where: { $0.id == id })?.chat?.liveID ?? bot.chat?.liveID ?? startedChats[id] {
            do {
                try await client.renewInstructions(ofChat: chat, forBot: bot.name)
            } catch {
                guard thisLoad == loadCount else { return PersonalitySave(saved: true, said: nil) }
                return PersonalitySave(saved: true, said: "Saved, but the gateway couldn't refresh this chat, so the bot may keep its old personality for now.")
            }
        }
        return PersonalitySave(saved: true, said: nil)
    }

    /// How full a bot's chat is and what it has used. Only a chat open on the gateway can
    /// say, so nil until one has been sent to in this run of the app.
    public func usage(of bot: Bot) async -> ChatUsage? {
        await chats[bot.id]?.usage(for: bot)
    }

    /// A missing list is different from a successful read with no jobs.
    public func routines(of bot: Bot, requireComplete: Bool = false) async -> [Routine]? {
        let load = loadCount
        guard let connection = try? await client(in: load),
              let rows = try? await connection.routines(of: bot.name, isMain: bot.isDefault, requireComplete: requireComplete),
              load == loadCount, !deleting.contains(bot.id) else { return nil }
        // Names can contain commands or context references. Use them only
        // for the local label, never in the request sent to the bot.
        routineTitles[bot.id] = Dictionary(uniqueKeysWithValues: rows.compactMap {
            $0.profile == bot.id ? ($0.id, $0.shownName) : nil
        })
        return rows
    }

    public private(set) var routineTitles: [Bot.ID: [Routine.ID: String]] = [:]
    public private(set) var changingRoutines: Set<Bot.ID> = []
    /// Also refresh a chat beside an open pane, even if a quick change began
    /// and finished between two frames.
    private var routineRevisions: [Bot.ID: Int] = [:]

    public func routineRevision(for id: Bot.ID) -> Int { routineRevisions[id, default: 0] }

    /// Keep a second pane from submitting another change before this one settles.
    public func toggleRoutine(_ routine: Routine, of bot: Bot, in load: Int) async -> Bool {
        guard load == loadCount, routine.profile == bot.id, routine.canChange,
              bots.contains(where: { $0.id == bot.id }), !deleting.contains(bot.id),
              changingRoutines.insert(bot.id).inserted else { return false }
        defer {
            if load == loadCount {
                changingRoutines.remove(bot.id)
                routineRevisions[bot.id, default: 0] += 1
            }
        }
        do {
            let connection = try await client(in: load)
            guard load == loadCount, !deleting.contains(bot.id), bots.contains(where: { $0.id == bot.id }) else { return false }
            try await connection.setRoutine(routine, enabled: !routine.isEnabled, of: bot.name)
            Telemetry.shared.record(.routineManaged(action: .toggled))
            return load == loadCount
        } catch { return false }
    }

    /// The gateway turned out not to keep what this app notes about a bot, so its name and
    /// face stop being offered for change.
    public private(set) var cannotEditBots = false

    /// The slash commands this gateway offers, by name, read once per gateway. None where
    /// it has no list of them (then the message box offers no commands at all) or until read.
    private(set) var offeredCommands: Set<String> = []
    /// The list has been read, or the gateway has none: what is offered is known.
    private(set) var commandsKnown = false
    /// Coarse `major.minor` version of the currently connected gateway (updates `TelemetryModel.shared`).
    public func currentGatewayVersionBucket() async -> TelemetryEvent.GatewayVersionBucket {
        guard let client else { return .unknown }
        let thisLoad = loadCount
        let raw = await client.hermesVersion()
        let bucket = TelemetryEvent.GatewayVersionBucket(parsing: raw)
        if thisLoad == loadCount {
            TelemetryModel.shared.updateGatewayVersion(raw)
        }
        return bucket
    }

    /// The gateway's Hermes is new enough to keep `/yolo` to the chat named; see
    /// `GatewayClient.keepsYoloToOneChat`. Read with the list.
    private(set) var yoloKeptToOneChat = false
    /// The one read under way, which every chat that asks waits for. The roster's, not a
    /// view's: a view going away must not cancel it for the next.
    private var commandsReading: Task<Void, Never>?

    /// Whether the gateway's Hermes keeps `/yolo` to one chat, asked afresh when what was
    /// read with the list said not: that read takes a failed look at the version for an old
    /// Hermes, and one failure must not keep `/yolo` from a current one for the connection.
    func keepsYoloToOneChat() async -> Bool {
        guard !yoloKeptToOneChat else { return true }
        let thisLoad = loadCount
        guard let client = try? await client(in: thisLoad) else { return false }
        let kept = GatewayClient.keepsYoloToOneChat(version: await client.hermesVersion())
        guard thisLoad == loadCount else { return false }
        if kept { yoloKeptToOneChat = true }
        return kept
    }

    public func readCommands() async {
        guard !commandsKnown else { return }
        if let commandsReading { return await commandsReading.value }
        let thisLoad = loadCount
        let reading = Task { [weak self] in
            guard let self else { return }
            do {
                let client = try await self.client(in: thisLoad)
                var offered = try await client.offeredCommands()
                let version = await client.hermesVersion()
                // Where the session authority handles chats it refuses these through slash.exec.
                if await client.usesSessionAuthority { offered.subtract(SlashCommand.refusedBySessionAuthority) }
                guard thisLoad == self.loadCount else { return }
                self.offeredCommands = offered
                self.yoloKeptToOneChat = GatewayClient.keepsYoloToOneChat(version: version)
                TelemetryModel.shared.updateGatewayVersion(version)
                self.commandsKnown = true
            } catch GatewayError.unsupported {
                if thisLoad == self.loadCount { self.commandsKnown = true }
            } catch {
                // Asked again the next time a chat opens or a command is typed.
            }
        }
        commandsReading = reading
        await reading.value
        if commandsReading == reading { commandsReading = nil }
    }

    /// Asks for the selected bot's details to be shown, and its model picker opened, as
    /// `/model` and `/reasoning` with nothing after them do.
    public private(set) var detailsAsks = 0
    public private(set) var modelPickAsks = 0
    /// The chat the last ask came from (its target's id), so where several chats are on
    /// screen at once only that one answers.
    public private(set) var detailsAskedFrom: ChatTarget.ID?
    func showDetails(pickingModel: Bool, from target: ChatTarget? = nil) {
        detailsAskedFrom = target?.id
        if pickingModel { modelPickAsks += 1 }
        detailsAsks += 1
    }

    /// The gateway turned out not to list models or not to save one on a bot, so a bot's
    /// model is shown as words and not offered for change.
    public private(set) var cannotPickModel = false
    /// The gateway turned out not to read or save how hard a bot thinks.
    public private(set) var cannotSetReasoning = false
    /// Saves of a bot's model and reasoning, one at a time per bot and in the order asked,
    /// so a quick second choice is never overtaken by the first.
    private var settingsSaving: [Bot.ID: Task<Void, Never>] = [:]

    /// Starts the provider question's short hold on the window for a connection just made.
    /// Reloads and reconnects in the run after the question was asked do not start it again.
    private func beginProviderQuestion(load: Int) {
        guard load == loadCount, !providerAskedThisRun, !providerSkippedThisRun, !providerUnsettled else { return }
        providerUnsettled = true
        providerUnsettledTask?.cancel()
        providerUnsettledTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.providerUnsettledTask = nil
            self.providerUnsettled = false
        }
    }

    /// The question was answered, skipped or left behind, so the window no longer waits for it.
    private func settleProviderQuestion() {
        providerUnsettledTask?.cancel()
        providerUnsettledTask = nil
        providerUnsettled = false
    }

    /// Asks once whether this gateway has a provider. Any error, including a gateway too old
    /// to know the method, leaves things exactly as they were: no step is shown.
    func noteProviderStatus(client: GatewayClient, load: Int) async {
        guard load == loadCount, !providerAskedThisRun, !providerSkippedThisRun, self.client === client else { return }
        providerAskedThisRun = true
        let configured = try? await client.providerIsConfigured()
        guard self.client === client, load == loadCount else { return }
        if let configured {
            providerWasConfigured = configured
            canAddProvider = true
        }
        needsProvider = configured == false && !providerSkippedThisRun
        settleProviderQuestion()
    }

    /// The "Skip for now" link: nothing is connected, and this gateway is not asked again in this run.
    public func skipProvider() {
        providerSkippedThisRun = true
        providerAddedFromSettings = false
        needsProvider = false
        settleProviderQuestion()
    }

    /// Opens the same provider step from Settings, without treating it as the first-run question.
    public func addProvider() {
        guard canAddProvider, phase == .loaded else { return }
        providerAddedFromSettings = true
        needsProvider = true
        let thisLoad = loadCount
        providerStatusRefresh?.cancel()
        providerStatusRefresh = Task { @MainActor [weak self] in
            guard let self,
                  let gatewayClient = try? await self.client(in: thisLoad),
                  let configured = try? await gatewayClient.providerIsConfigured(),
                  thisLoad == self.loadCount
            else { return }
            self.providerWasConfigured = configured
        }
    }

    /// Leaves a provider step opened from Settings. The gateway may be opened into it again.
    public func cancelAddingProvider() {
        needsProvider = false
        providerAddedFromSettings = false
        settleProviderQuestion()
    }

    /// The Connected step's Start or Done: a provider is in place and the step is over.
    public func providerConnected() {
        providerAddedFromSettings = false
        needsProvider = false
        settleProviderQuestion()
    }

    public func setupProviders() async throws -> [SetupProvider] {
        try await client(in: loadCount).setupProviders()
    }

    public func startProviderSignIn(_ provider: String) async throws -> SignInStart {
        let thisLoad = loadCount
        let gatewayClient = try await client(in: thisLoad)
        await providerStatusRefresh?.value
        guard thisLoad == loadCount else { throw CancellationError() }
        let givesModel = providerWasConfigured != true
        let start = try await gatewayClient.startSignIn(provider)
        guard thisLoad == loadCount else {
            await gatewayClient.cancelSignIn(session: start.session)
            throw CancellationError()
        }
        providerSignInClients[start.session] = (thisLoad, gatewayClient, givesModel)
        return start
    }

    private func signInClient(for session: String) throws -> GatewayClient {
        guard let signIn = providerSignInClients[session], signIn.load == loadCount else { throw CancellationError() }
        return signIn.client
    }

    public func providerSignInStatus(_ provider: String, session: String, wait: Duration = .seconds(20)) async throws -> SignInStatus {
        let status = try await signInClient(for: session).signInStatus(provider, session: session, wait: wait)
        _ = try signInClient(for: session)
        return status
    }

    public func submitProviderSignInCode(_ code: String, provider: String, session: String) async throws -> SignInStatus {
        let status = try await signInClient(for: session).submitSignInCode(code, provider: provider, session: session)
        _ = try signInClient(for: session)
        return status
    }

    public func cancelProviderSignIn(session: String) async {
        guard let signIn = providerSignInClients.removeValue(forKey: session) else { return }
        await signIn.client.cancelSignIn(session: session)
    }

    /// The provider step went away with a browser sign-in still waiting. If the browser
    /// already finished, take up its approval; otherwise end the sign-in it left behind.
    /// Says whether an approval was taken up, so a step still on screen can say it connected.
    @discardableResult
    public func leaveProviderSignIn(provider: String, session: String) async -> Bool {
        // One already being taken up goes on by itself; leaving does not wait for it.
        if providerApprovals[session] != nil { return true }
        guard let signIn = providerSignInClients[session], signIn.load == loadCount else { return false }
        let status = try? await signIn.client.signInStatus(provider, session: session, wait: .zero)
        // Begun while that was asked (the poll's, or a pasted code's): it goes on by itself,
        // and cancelling now would take its binding from under it.
        if providerApprovals[session] != nil { return true }
        guard let now = providerSignInClients[session], now.load == signIn.load, now.client === signIn.client else { return false }
        if case .approved(let model)? = status {
            await providerSignInApproved(provider: provider, model: model, session: session)
            return true
        }
        await cancelProviderSignIn(session: session)
        return false
    }

    /// A finished sign-in no longer gets answers or cancellation traffic.
    public func forgetProviderSignIn(session: String) {
        providerSignInClients.removeValue(forKey: session)
    }

    func checkProviderKey(_ key: String, env: String) async throws -> KeyCheck {
        try await client(in: loadCount).checkKey(key, env: env)
    }

    /// How checking and then saving a key came out. A refusal is answered before anything is saved.
    public enum ProviderKeyOutcome: Equatable, Sendable {
        case saved(checked: Bool), refused(String)
    }

    /// Checks a key with its provider first, and saves it only when accepted or impossible to check.
    public func connectProviderKey(_ key: String, provider: SetupProvider) async throws -> ProviderKeyOutcome {
        guard case .key(let env) = provider.way else { return .saved(checked: true) }
        let thisLoad = loadCount
        let gatewayClient = try await client(in: thisLoad)
        let checked: Bool
        switch try await gatewayClient.checkKey(key, env: env) {
        case .refused(let message): return .refused(message)
        case .accepted: checked = true
        case .notChecked: checked = false
        }
        guard thisLoad == loadCount else { throw CancellationError() }
        _ = try await saveProviderKey(key, provider: provider.id, client: gatewayClient, load: thisLoad)
        return .saved(checked: checked)
    }

    /// Saves the key; when this is the gateway's first provider, gives the main bot a model of it.
    /// The model save is best-effort: the key being connected is still a success without it.
    func saveProviderKey(_ key: String, provider: String, client boundClient: GatewayClient? = nil, load boundLoad: Int? = nil) async throws -> String? {
        let thisLoad = boundLoad ?? loadCount
        let gatewayClient: GatewayClient
        if let boundClient { gatewayClient = boundClient } else { gatewayClient = try await client(in: thisLoad) }
        await providerStatusRefresh?.value
        guard thisLoad == loadCount else { throw CancellationError() }
        let shouldGiveModel = providerWasConfigured != true
        let model = try await gatewayClient.saveKey(key, provider: provider)
        guard thisLoad == loadCount else { throw CancellationError() }
        providerWasConfigured = true
        if shouldGiveModel, let model {
            await giveMainBotModel(provider: provider, model: model, client: gatewayClient, load: thisLoad)
        }
        return model
    }

    /// Gives the main bot a model of a provider that was just connected, when it is not on
    /// that provider already. A refusal here is deliberately not a failure of the connection.
    private func giveMainBotModel(provider: String, model: String, client gatewayClient: GatewayClient? = nil, load thisLoad: Int? = nil, stillBound: (@MainActor () -> Bool)? = nil) async {
        guard !model.isEmpty, let main = mainBot else { return }
        func stillWanted() -> Bool {
            (thisLoad == nil || thisLoad == loadCount) && (stillBound?() ?? true)
        }
        var slug = provider
        if let gatewayClient {
            let options = try? await gatewayClient.modelOptions(forBot: main.name)
            guard stillWanted() else { return }
            if let row = options?.providers.first(where: { $0.isCalled(provider) }) {
                slug = row.slug
                if let current = main.provider, row.isCalled(current) { return }
            }
        } else if main.provider == provider {
            return
        }
        let choice = ModelChoice(provider: slug, model: model)
        guard stillWanted() else { return }
        var outcome = await setModel(choice, for: main, client: gatewayClient, load: thisLoad, stillWanted: stillWanted)
        if case .needsConfirming = outcome {
            guard stillWanted() else { return }
            outcome = await setModel(choice, for: main, confirmed: true, client: gatewayClient, load: thisLoad, stillWanted: stillWanted)
        }
    }

    /// After a browser sign-in. The gateway sometimes names the model it put the sign-in on;
    /// otherwise the provider's first featured (else first) model is read back.
    public func providerSignInApproved(provider: String, model: String?, session: String? = nil) async {
        if let session {
            if let running = providerApprovals[session] {
                await running.value
                return
            }
            let approval = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runProviderSignInApproval(provider: provider, model: model, session: session)
            }
            providerApprovals[session] = approval
            await approval.value
            if providerApprovals[session] == approval { providerApprovals.removeValue(forKey: session) }
        } else {
            await runProviderSignInApproval(provider: provider, model: model, session: nil)
        }
    }

    private func runProviderSignInApproval(provider: String, model: String?, session: String?) async {
        let signIn: (load: Int, client: GatewayClient, givesModel: Bool)?
        let exactBinding: (@MainActor () -> Bool)?
        if let session {
            guard let bound = providerSignInClients[session], bound.load == loadCount else { return }
            signIn = bound
            exactBinding = {
                guard let now = self.providerSignInClients[session] else { return false }
                return now.load == bound.load && now.client === bound.client
            }
        } else {
            signIn = nil
            exactBinding = nil
        }
        defer {
            if let session, exactBinding?() == true { providerSignInClients.removeValue(forKey: session) }
        }
        let thisLoad = signIn?.load ?? loadCount
        let gatewayClient: GatewayClient
        if let signIn {
            gatewayClient = signIn.client
        } else {
            do { gatewayClient = try await client(in: thisLoad) } catch { return }
        }
        func stillWanted() -> Bool {
            thisLoad == loadCount && (exactBinding?() ?? true)
        }
        await providerStatusRefresh?.value
        guard stillWanted() else { return }
        let shouldGiveModel = signIn?.givesModel ?? (providerWasConfigured != true)
        providerWasConfigured = true
        guard shouldGiveModel else { return }
        do {
            let options = try await gatewayClient.modelOptions(forBot: "default")
            guard stillWanted() else { return }
            guard let row = options.providers.first(where: { $0.isCalled(provider) }) else { return }
            let chosen = model?.isEmpty == false ? model! : (row.featured.first ?? row.models.first)
            if let chosen {
                await giveMainBotModel(provider: row.slug, model: chosen, client: gatewayClient, load: thisLoad, stillBound: exactBinding)
            }
        } catch {
            // The sign-in still stands; the main bot keeps whatever model it had.
        }
    }

    /// Counts the models this app has saved on each bot, in the order saved.
    private var modelSavesMade: [Bot.ID: Int] = [:]
    public func modelSaves(of bot: Bot) -> Int { modelSavesMade[bot.id] ?? 0 }

    /// The models a bot could run on, or nil when there are none to offer: the gateway
    /// does not list them (then never asked again on this gateway), could not just now,
    /// or is signed in to no provider.
    public func modelOptions(for bot: Bot) async -> ModelOptions? {
        await modelsRead(for: bot)?.options
    }

    /// The models a bot could run on, with how many of its model saves had been made when
    /// they were asked for: the model the list names as the bot's is the newest word on it
    /// until this app saves another (`modelSaves(of:)` moves on).
    public func modelsRead(for bot: Bot) async -> (options: ModelOptions, savesBefore: Int)? {
        guard !cannotPickModel else { return nil }
        let thisLoad = loadCount
        // After any change still being saved, so a pane opened meanwhile shows what it made.
        _ = await settingsSaving[bot.id]?.value
        let savesBefore = modelSaves(of: bot)
        do {
            let options = try await client(in: thisLoad).modelOptions(forBot: bot.name)
            return options.providers.isEmpty ? nil : (options, savesBefore)
        } catch GatewayError.unsupported {
            if thisLoad == loadCount { cannotPickModel = true }
            return nil
        } catch {
            return nil
        }
    }

    /// How hard a bot thinks, as saved on it. Nil when that can't be read.
    public func reasoning(of bot: Bot) async -> ReasoningLevel? {
        guard !cannotSetReasoning else { return nil }
        let thisLoad = loadCount
        _ = await settingsSaving[bot.id]?.value
        do {
            return try await client(in: thisLoad).reasoning(ofBot: bot.name)
        } catch GatewayError.unsupported {
            if thisLoad == loadCount { cannotSetReasoning = true }
            return nil
        } catch {
            return nil
        }
    }

    public enum ModelSaving: Equatable, Sendable {
        case saved
        /// Hermes wants the person to agree first, in these words. Nothing was saved.
        case needsConfirming(String)
        case failed(String)
    }

    /// Saves the model a bot runs on, on the bot. `confirmed` once the person has agreed
    /// to what Hermes asked.
    public func setModel(_ choice: ModelChoice, for bot: Bot, confirmed: Bool = false, client boundClient: GatewayClient? = nil, load boundLoad: Int? = nil, stillWanted: (@MainActor () -> Bool)? = nil) async -> ModelSaving {
        guard !deleting.contains(bot.id) else { return .failed("This bot is being deleted.") }
        let thisLoad = boundLoad ?? loadCount
        let name = bot.name
        let outcome: ModelSaving = await oneAtATime(for: bot.id) { [weak self] in
            guard let self else { return .failed("") }
            do {
                let client: GatewayClient
                if let boundClient { client = boundClient } else { client = try await self.client(in: thisLoad) }
                if let stillWanted, !stillWanted() { return .failed("") }
                switch try await client.setModel(choice, forBot: name, confirmed: confirmed) {
                case .saved:
                    // Shown from what was saved, in the order saved, whether or not the roster
                    // can be read again just now.
                    if thisLoad == self.loadCount, let index = self.bots.firstIndex(where: { $0.id == name }) {
                        self.changeCount += 1
                        self.bots[index] = self.bots[index].running(choice.model, on: choice.provider)
                        self.modelSavesMade[name, default: 0] += 1
                    }
                    return .saved
                case .needsConfirming(let said): return .needsConfirming(said)
                }
            } catch GatewayError.unsupported {
                if thisLoad == self.loadCount { self.cannotPickModel = true }
                return .failed("This gateway doesn't let this app change a bot's model.")
            } catch GatewayError.rejected(code: 0, message: GatewayClient.modelNotSaved) {
                return .failed(GatewayClient.modelNotSaved)
            } catch {
                return .failed("Couldn't save that. \(self.text(for: error))")
            }
        }
        // Shown from the gateway, which now holds it.
        if outcome == .saved, thisLoad == loadCount { await refreshBots() }
        return outcome
    }

    /// Saves how hard a bot thinks, on the bot. Returns what went wrong, or nil.
    public func setReasoning(_ level: ReasoningLevel, for bot: Bot) async -> String? {
        guard !deleting.contains(bot.id) else { return "This bot is being deleted." }
        let thisLoad = loadCount
        let name = bot.name
        return await oneAtATime(for: bot.id) { [weak self] in
            guard let self else { return nil }
            do {
                try await self.client(in: thisLoad).setReasoning(level, forBot: name)
                if thisLoad == self.loadCount { self.reasoningSaved[name] = level }
                return nil
            } catch GatewayError.unsupported {
                if thisLoad == self.loadCount { self.cannotSetReasoning = true }
                return "This gateway doesn't let this app change how hard a bot thinks."
            } catch GatewayError.rejected(code: 4030, _) {
                // Hermes's own words name a settings key and file, which are not for here.
                return "An administrator has fixed how hard this bot thinks, so it can't be changed here."
            } catch {
                return "Couldn't save that. \(self.text(for: error))"
            }
        }
    }

    /// The reasoning this app last saved on each bot, for a pane already open to follow a
    /// change made from the message box.
    public private(set) var reasoningSaved: [Bot.ID: ReasoningLevel] = [:]

    /// Runs `work` once every earlier save of this bot's model or reasoning has ended.
    private func oneAtATime<T: Sendable>(for id: Bot.ID, _ work: @escaping @MainActor () async -> T) async -> T {
        let earlier = settingsSaving[id]
        let task = Task { @MainActor in
            _ = await earlier?.value
            return await work()
        }
        settingsSaving[id] = Task { _ = await task.value }
        return await task.value
    }

    /// Bots being deleted, so one is not asked for twice.
    public private(set) var deleting: Set<Bot.ID> = []
    /// The gateway turned out not to offer deleting bots, so the app stops offering it.
    public private(set) var cannotDeleteBots = false

    /// Deletes a bot for good, with its chat. The main bot can't be deleted. Returns what
    /// went wrong, or nil.
    public func delete(_ bot: Bot) async -> String? {
        guard !bot.isDefault else { return "The main bot can't be deleted." }
        guard !deleting.contains(bot.id) else { return nil }
        let thisLoad = loadCount
        deleting.insert(bot.id)
        waitingChanged()
        // Nothing more is noted on a bot on its way out.
        readSaves[bot.id]?.cancel()
        readSaves[bot.id] = nil
        // Only this gateway's: by then the app may be on another, with a bot of the same name.
        defer {
            if thisLoad == loadCount {
                deleting.remove(bot.id)
                waitingChanged()
            }
        }
        do {
            // After any change to it still being saved, so that cannot land on a bot of the
            // same name made later. Nothing new is taken for it from here on; see `update`.
            _ = await saving[bot.id]?.value
            _ = await settingsSaving[bot.id]?.value
            let client = try await client(in: thisLoad)
            try await client.deleteBot(id: bot.name)
        } catch {
            guard thisLoad == loadCount else { return nil }
            // No clear answer does not mean it was not done: see whether the bot is still there.
            let unclear: Bool
            switch error {
            // A refusal too: a gateway can take the bot away and still report trouble
            // clearing up after it, as one did when files of the bot's were still open.
            case GatewayError.timedOut, GatewayError.connectionLost, GatewayError.rejected: unclear = true
            default: unclear = false
            }
            if unclear {
                approvalsStateChanged(because: "The bots on the gateway changed since this was read.")
                let read = await refreshBots()
                guard thisLoad == loadCount else { return nil }
                if read, !bots.contains(where: { $0.id == bot.id }) {
                    forget(bot)
                    return nil
                }
                if case GatewayError.rejected(let code, let message) = error, code != 5016 {
                    let said = Self.gist(of: message)
                    if read { return said.isEmpty ? "The gateway didn't delete the bot." : "The gateway didn't delete the bot: \(said)" }
                    return "The gateway reported a problem deleting the bot, and then couldn't be reached to see whether it is gone."
                }
                return read
                    ? "The gateway didn't finish deleting the bot. It is still there."
                    : "The gateway didn't answer, so the bot may or may not be deleted. Check again when it is back in reach."
            }
            switch error {
            case GatewayError.unsupported:
                // Not a failure: Delete is no longer offered, and the person who has just
                // confirmed one is told why nothing happened, as when making a bot.
                cannotDeleteBots = true
                return "Delete isn't offered from here on. The bot can still be deleted from Hermes itself."
            default:
                return "Couldn't delete the bot. \(text(for: error))"
            }
        }
        guard thisLoad == loadCount else { return nil }
        forget(bot)
        await refreshBots()
        guard thisLoad == loadCount else { return nil }
        groupState.keepsShowing = true
        if selected == nil { selectedID = mainBot?.id ?? bots.first?.id }
        groupState.keepsShowing = false
        return nil
    }

    /// The point of what a command said when it failed: its line marked as the error, or
    /// failing that its last line, and not the screenful that came before.
    static func gist(of output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let line = lines.last { $0.hasPrefix("Error:") }.map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) } ?? lines.last ?? ""
        return line.count > 240 ? String(line.prefix(240)) + "…" : line
    }

    /// Takes a deleted bot off the roster at once, without waiting to read it again.
    /// Nothing the bot had begun goes on.
    private func forget(_ bot: Bot) {
        // A bot made later under the same name is not shown this one's files, nor handed
        // one that was still being fetched for it.
        files.removeAllObjects()
        filesEpoch += 1
        chats[bot.id]?.questions.onChange = nil
        chats[bot.id]?.abandon()
        chats[bot.id] = nil
        openingInBackground[bot.id] = nil
        // What was kept for its connection cards, which being shown as waiting kept from expiring.
        connectionMemory.forget(owner: bot.id)
        saving[bot.id] = nil
        settingsSaving[bot.id] = nil
        // A bot made again under the same name is another bot.
        soulSaving[bot.id] = nil
        startedChats[bot.id] = nil
        unsavedSouls[bot.id] = nil
        readSaves[bot.id]?.cancel()
        readSaves[bot.id] = nil
        readThrough[bot.id] = nil
        shownThrough[bot.id] = nil
        shownMarks[bot.id] = nil
        pinning[bot.id] = nil
        marking[bot.id] = nil
        readAsked[bot.id] = nil
        turnedTo[bot.id] = nil
        unclearable[bot.id] = nil
        previews[bot.id] = nil
        unread.remove(bot.id)
        changeCount += 1
        bots.removeAll { $0.id == bot.id }
        approvalsStateChanged(because: "The bots on the gateway changed since this was read.")
        looks[bot.id] = nil
        waitingChanged()
        groupState.keepsShowing = true
        if selectedID == bot.id || selected == nil { selectedID = mainBot?.id ?? bots.first?.id }
        groupState.keepsShowing = false
    }

    /// Forgets the saved gateway and goes back to setting one up. The app stops using the
    /// gateway even if the Keychain will not give the token up, and then says so.
    public func signOut() async {
        if let scope = await gatewayCacheScope() {
            onSignOutCacheScope?(scope)
        }
        macLink.reset(forget: true)

        // Capture ONLY the departing gateway account's DeviceAccess targets BEFORE disconnecting
        // or clearing Keychain, using local cached metadata for DeviceAccess lookup so sign-out
        // adds no extra network RPC or DNS lookup on top of existing connection cleanup.
        let departingConnections = deviceConnections
        let clientInstallID = await webClient?.installID
        let departingKey = departingConnections?.file?.lastPathComponent
            ?? store.deviceAccessKey
        let departingInstallID = departingConnections?.gatewayInstallID
            ?? clientInstallID
            ?? store.deviceInstallID
        let departingAccount = departingConnections?.gatewayAccount ?? store.deviceAccount
        let accessFolder = departingConnections?.file?.deletingLastPathComponent() ?? deviceAccessFolder

        struct DepartingBrowserTarget {
            let file: URL?
            let scopeKey: String
            let profiles: [String]
            let pendingWipes: [DeviceConnections.PendingBrowserWipe]
            let installID: String?
            let account: String?
        }
        var targets: [DepartingBrowserTarget] = []
        var seenFiles: Set<URL> = []
        if let connections = departingConnections, !connections.isSample {
            let standardized = connections.file?.standardizedFileURL
            if let standardized { seenFiles.insert(standardized) }
            targets.append(DepartingBrowserTarget(
                file: connections.file,
                scopeKey: connections.scopeKey,
                profiles: Array(connections.phoneBrowserProfiles),
                pendingWipes: connections.pendingBrowserWipes,
                installID: departingInstallID,
                account: departingAccount
            ))
        }
        if let folder = accessFolder,
           let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            for file in files {
                let standardized = file.standardizedFileURL
                if seenFiles.contains(standardized) { continue }
                let matchesKey = departingKey != nil && file.lastPathComponent == departingKey
                let record = DeviceConnections.readPersistedBrowserRecord(from: file)
                // Only match sibling LAN/Tailscale origin files for signed-in accounts when BOTH
                // installID and account are non-empty, equal, and NOT the shared "Token account" label
                // (token accounts already share one install-scoped `identity.key`).
                let matchesInstallAccount: Bool = {
                    guard let recInstall = record?.installID, !recInstall.isEmpty,
                          let depInstall = departingInstallID, !depInstall.isEmpty,
                          recInstall == depInstall,
                          let recAcc = record?.account, !recAcc.isEmpty,
                          let depAcc = departingAccount, !depAcc.isEmpty,
                          recAcc != "Token account", depAcc != "Token account" else { return false }
                    return recAcc == depAcc
                }()
                guard matchesKey || matchesInstallAccount else { continue }
                seenFiles.insert(standardized)
                if let record {
                    targets.append(DepartingBrowserTarget(
                        file: file,
                        scopeKey: record.scopeKey,
                        profiles: record.profiles,
                        pendingWipes: record.pendingWipes,
                        installID: record.installID ?? departingInstallID,
                        account: record.account ?? departingAccount
                    ))
                } else if matchesKey {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }

        // Strip all device grants/writes on disk AND mark `pendingBrowserWipe = true` BEFORE any
        // async wipe or reconnect so a force-quit can never revive old grants OR reopen old cookies.
        for target in targets {
            if let file = target.file {
                if onClearPhoneBrowserData != nil {
                    DeviceConnections.stripToPendingBrowserWipe(
                        file: file,
                        scopeKey: target.scopeKey,
                        failedProfiles: Set(target.profiles),
                        pendingWipes: target.pendingWipes,
                        installID: target.installID,
                        account: target.account
                    )
                } else {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }

        // Disconnect and transition UI immediately before awaiting WebKit store cleanup.
        store.setLeftSynced(true)
        let old = forgetConnection()
        resetRegularChatsForSignOut()
        phase = .needsSetup
        findSavedConnections()

        let clearHook = onClearPhoneBrowserData
        let clearing = Task { () -> Bool in
            let keychainOK = (try? await keeper.clear()) != nil
            if let clearHook {
                for target in targets {
                    let failed = await clearHook(target.scopeKey, target.profiles)
                    var remainingPending: [DeviceConnections.PendingBrowserWipe] = []
                    for extra in target.pendingWipes where extra.scopeKey != target.scopeKey {
                        let extraFailed = await clearHook(extra.scopeKey, extra.profiles)
                        if !extraFailed.isEmpty {
                            remainingPending.append(DeviceConnections.PendingBrowserWipe(
                                scopeKey: extra.scopeKey,
                                profiles: Array(extraFailed).sorted()
                            ))
                        }
                    }
                    if let file = target.file {
                        if failed.isEmpty && remainingPending.isEmpty {
                            try? FileManager.default.removeItem(at: file)
                        } else {
                            DeviceConnections.stripToPendingBrowserWipe(
                                file: file,
                                scopeKey: target.scopeKey,
                                failedProfiles: failed,
                                pendingWipes: remainingPending,
                                installID: target.installID,
                                account: target.account
                            )
                        }
                    }
                }
            }
            return keychainOK
        }
        // Setup waits for BOTH Keychain clear and bounded WebKit/file cleanup before saving a new connection.
        self.clearing = Task { _ = await clearing.value }

        let cleared = await clearing.value
        // Said only while setup is still what is on screen: a gateway connected since then
        // has its own token, safely saved after this finished.
        if phase == .needsSetup {
            setupNotice = cleared ? nil
                : "Disconnected, but the token could not be removed from the Keychain. Remove “HermesBot gateway token” in Keychain Access."
        }
        await old?.disconnect()
    }

    /// Drops everything belonging to the current gateway, at once, before anything is
    /// awaited: nothing begun for it may go on to reach the next one. Returns the old
    /// connection for the caller to close.
    private func forgetConnection() -> GatewayClient? {
        #if os(iOS)
        revokeSharing?()
        #endif
        resetInterruption()
        retryableLaunch = false
        retrying = false
        macLink.reset()
        resumablePhoneTurns.removeAll()
        deviceConnections?.deactivate()
        deviceConnections = nil
        TelemetryModel.shared.resetGatewayVersion()
        loadCount += 1
        changingRoutines.removeAll()
        routineRevisions.removeAll()
        routineTitles.removeAll()
        for chat in chats.values { chat.abandon() }
        let old = client
        client = nil
        // The helper for Hermes on this Mac goes with the connection it served, and so
        // does that of any connection still being made: with no helper it gets no pass.
        providerStatusRefresh?.cancel()
        providerStatusRefresh = nil
        signIn = nil
        signInNotSaved = false
        signInAsked = nil
        isTakingSynced = false
        refusedSecrets = [:]
        letBackInAt = nil
        failingOver?.cancel()
        failingOver = nil
        failoverAt = nil
        consecutiveUnauthorized = 0
        // A provider sign-in still waiting ends on the gateway it began on, since nothing here
        // will take it up now. One whose approval is under way was already given in the
        // browser, so there is nothing to end (its model is not saved here, the load moving on).
        let waiting = providerSignInClients.filter { providerApprovals[$0.key] == nil }.map { ($0.key, $0.value.client) }
        let endingSignIns = waiting.isEmpty ? nil : Task {
            for (session, client) in waiting { await client.cancelSignIn(session: session) }
        }
        #if os(macOS)
        let helpers = pendingLocals + (local.map { [$0] } ?? [])
        local = nil
        pendingLocals = []
        // Once those are ended: on this Mac each request needs a pass from the helper.
        if !helpers.isEmpty { Task { await endingSignIns?.value; for helper in helpers { await helper.stop() } } }
        #else
        _ = endingSignIns
        #endif
        bots = []
        looks = [:]
        previews = [:]
        for chat in chats.values {
            chat.questions.onChange = nil
            chat.questions.forget()
        }
        chats = [:]
        regularState.reset()
        groupState.reset()
        liveSessions = [:]
        unclaimed = [:]
        openingInBackground = [:]
        lookingTask = nil
        unclaimedGeneration = 0
        unclaimedRefreshedThrough = 0
        refreshing = nil
        refreshWantedIn = nil
        pendingNotificationBotID = nil
        seenQuestions = []
        seenQuestionSet = []
        alerts.clearAll()
        approvals = .unknown
        approvalsProblem = nil
        approvalsOffered = false
        approvalsClient = nil
        approvalsBots = nil
        approvalsChangeNote = nil
        approvalsInterruption = nil
        approvalsLastEvery = nil
        approvalsListings = []
        approvalsListingsLost = [:]
        approvalsThrough = nil
        // Nothing asked of the gateway left says anything now. A change still under way stops
        // at its next step and lets go of its hold as it unwinds.
        approvalsAsked += 1
        approvalsEpoch += 1
        connectionUpdates = [:]
        connectionMemory.clear()
        turnsEndedUnclaimed = [:]
        heldForRecheck = [:]
        // A look asked for on the gateway being left is not for the next one.
        lookAgain = nil
        endedLately = []
        selectedID = nil
        // The bots viewed were another gateway's.
        history = BotHistory()
        gatewayAddress = nil
        files.removeAllObjects()
        keptFiles = [:]
        filesEpoch += 1
        // A name belonged to the gateway being left.
        gatewayNickname = nil
        // What one gateway can't do says nothing about the next.
        cannotMakeBots = false
        cannotListChatsAtWork = false
        cannotDeleteBots = false
        cannotEditBots = false
        cannotPickModel = false
        cannotSetReasoning = false
        needsProvider = false
        settleProviderQuestion()
        providerAskedThisRun = false
        providerSkippedThisRun = false
        canAddProvider = false
        providerWasConfigured = nil
        providerAddedFromSettings = false
        providerSignInClients = [:]
        providerApprovals = [:]
        offeredCommands = []
        commandsKnown = false
        commandsReading = nil
        yoloKeptToOneChat = false
        reasoningSaved = [:]
        settingsSaving = [:]
        watching?.cancel()
        watching = nil
        watchedClient = nil
        isWatchedClientAlive = false
        for save in readSaves.values { save.cancel() }
        readSaves = [:]
        mainNotesSaving?.cancel()
        mainNotesSaving = nil
        mainNotesRefused = false
        spaceOrderRefused = false
        readThrough = [:]
        pinning = [:]
        marking = [:]
        readAsked = [:]
        turnedTo = [:]
        unclearable = [:]
        unread = []
        cannotKeepRead = false
        watchWait = 1
        tokenRefused = false
        shownThrough = [:]
        shownMarks = [:]
        connecting = nil
        saving = [:]
        // Bots are known by name only within a gateway: another gateway's are other bots.
        soulSaving = [:]
        unsavedSouls = [:]
        startedChats = [:]
        deleting = []
        return old
    }
}

/// What went wrong, in words for the person using the app.
enum GatewayProblem {
    struct NotSetUp: Error {}
    struct BadAddress: Error {}
    static let signInEnded = "Your sign-in to this gateway has ended. Disconnect in Settings and sign in again."
    /// Where the person is asked to sign in again there and then.
    static let signInEndedAsking = "Your sign-in to this gateway has ended."
    static let thisMacRefused = "Hermes on this Mac didn't let the app in. Update Hermes and try again."
    /// Hermes on this Mac was connected to, and is not running now.
    struct ThisMacNotRunning: Error {}
    /// The address is reached over plain http and now leads out onto the internet.
    struct NoLongerPrivate: Error {}
    struct TokenUnreadable: Error {}
    struct KeychainLocked: Error {}

    static func text(for error: any Error) -> String {
        switch error {
        case is NotSetUp: "No gateway is set up."
        case is NoLongerPrivate: GatewayClient.notPrivate
        case is ThisMacNotRunning: "Hermes isn't running on this Mac. Start it and try again."
        case is BadAddress: "That doesn't look like a gateway address. It should be like nas.local:9119."
        case is TokenUnreadable: "The token for this gateway couldn't be read from the Keychain. Disconnect in Settings and connect again."
        case is KeychainLocked: "Unlock your device to connect to Hermes."
        case GatewayError.unauthorized(gatewayUsesSignIn: true):
            "The gateway refused the token. It may want you to sign in with a username and password: disconnect in Settings and connect again."
        case GatewayError.unauthorized: "The gateway refused the token."
        case GatewayError.unsupported(method: "sessions.messages"): "This gateway doesn't offer chat history."
        case GatewayError.unsupported: "This gateway doesn't offer bots."
        // Said as the client put it: nothing was sent, or this one request was refused.
        case GatewayError.rejected(code: 0, message: GatewayClient.notPrivate): GatewayClient.notPrivate
        case GatewayError.rejected(code: 403, message: "The gateway turned the request away."): "The gateway turned the request away."
        case GatewayError.rejected, GatewayError.unexpectedReply:
            "The gateway answered in a way this app doesn't understand."
        default: "Hermes isn't answering."
        }
    }
}

/// Every change to the saved gateway is made here, one at a time, each counted. A renewed
/// sign-in is saved only if nothing else has been saved or cleared since its session came
/// into use, and that is checked here, where the saving is done: checked anywhere else, a
/// disconnect could slip in between the check and the write.
actor SavedGatewayKeeper {
    private let store: GatewayStore
    /// The person's iCloud Keychain, where the app may use it.
    private let synced: SyncedGatewayStore?
    private var generation = 0
    /// The name iCloud was last given for the saved gateway, so it is not asked each time.
    private var sharedName: (address: String, name: String?)?

    init(store: GatewayStore, synced: SyncedGatewayStore? = nil) {
        self.store = store
        self.synced = synced
    }

    /// What is saved and the count of changes, as they stand at one moment.
    func read() -> (GatewayStore.Saved, generation: Int) {
        (store.read(), generation)
    }

    /// Why a gateway from iCloud is not saved after all.
    enum CalledOff: Error { case disconnected, removed }

    /// `taking` says that what opens it came from iCloud, and is the count of changes that
    /// stood as it began to be taken up: one left or removed meanwhile is not saved.
    func save(_ gateway: SavedGateway, taking: Int? = nil) throws -> Int {
        if let taking { try check(gateway.address, for: taking) }
        try store.save(gateway)
        generation += 1
        share(gateway.address, way: .token, secret: gateway.token, isTaken: taking != nil)
        return generation
    }

    func save(_ signIn: SavedSignIn, password: String, taking: Int? = nil) throws -> Int {
        if let taking { try check(signIn.address, for: taking) }
        try store.save(signIn)
        generation += 1
        share(signIn.address, way: .password(username: signIn.username), secret: password, isTaken: taking != nil)
        return generation
    }

    // MARK: iCloud

    /// The gateways the person's devices have connected to, the last one used first.
    func allSynced() -> [SyncedGateway] { synced?.all() ?? [] }

    /// One of them to take up, and the count of changes as it is.
    func toTake(_ address: String) -> (SyncedGateway?, generation: Int) {
        (allSynced().first { $0.address == address }, generation)
    }

    func removeSynced(_ address: String) throws { try synced?.remove(address) }

    private func check(_ address: String, for generation: Int) throws {
        guard generation == self.generation else { throw CalledOff.disconnected }
        guard allSynced().contains(where: { $0.address == address }) else { throw CalledOff.removed }
    }

    /// Connected to: kept for the person's other devices, with what opens it. Where that
    /// cannot be done the device goes on as it would without.
    private func share(_ address: String, way: SyncedGateway.Way, secret: String, isTaken: Bool) {
        // One only this device can reach is of no use to another.
        guard let synced, synced.takes(address) else { return }
        let there = synced.all().first { $0.address == address }
        // It comes to this device with the name it has on the others.
        if store.nickname == nil, let name = there?.name { store.setNickname(name) }
        if isTaken {
            // Whatever another device has done with it there meanwhile stands: what opens it
            // is not put back over a newer one, nor the gateway if it was taken out.
            store.setSharedAddress(address)
            guard var there else { return }
            there.usedAt = Date()
            there.secret = nil
            try? synced.keep(there)
            return
        }
        put(SyncedGateway(address: address, name: store.nickname, way: way, secret: secret), there: there)
    }

    /// Puts the saved gateway in iCloud, once, if it was saved before the app could: what
    /// another device has put there already stands.
    func shareSaved() {
        guard let synced, let address = store.address, store.sharedAddress != address, synced.takes(address) else { return }
        let there = synced.all().first { $0.address == address }
        var gateway = there ?? SyncedGateway(address: address, name: store.nickname, way: .token)
        switch store.read() {
        case .gateway(let saved):
            if there?.secret == nil, gateway.way == .token { gateway.secret = saved.token }
        case .signedIn(let saved):
            // The password was not kept, so it is not there to give.
            if there == nil { gateway.way = .password(username: saved.username) }
        case .nothing, .unreadable, .locked, .thisMac: return
        }
        put(gateway, there: there)
    }

    private func put(_ gateway: SyncedGateway, there: SyncedGateway?) {
        var gateway = gateway
        if gateway.way == there?.way, gateway.secret == there?.secret { gateway.secret = nil }
        guard (try? synced?.keep(gateway)) != nil else { return }
        store.setSharedAddress(gateway.address)
        sharedName = (gateway.address, gateway.name)
    }

    /// Notes in iCloud which Hermes the saved gateway is, once it has let the device in.
    func shareInstall() async {
        func unnoted() -> SyncedGateway? {
            guard let address = store.address, store.sharedAddress == address else { return nil }
            return synced?.all().first { $0.address == address && $0.installID == nil }
        }
        guard let before = unnoted(), let endpoint = GatewayEndpoint(before.address),
              case .found(let found) = await GatewayProbe.look(atExactly: endpoint), let id = found.installID,
              var there = unnoted(), there.address == before.address
        else { return }
        there.installID = id
        there.secret = nil
        try? synced?.keep(there)
    }

    /// Gives iCloud the name the saved gateway now has, so it is offered by it.
    func shareNickname() {
        guard let synced, let address = store.address, store.sharedAddress == address else { return }
        let name = store.nickname
        if let sharedName, sharedName == (address, name) { return }
        sharedName = (address, name)
        // One taken out since is not put back.
        guard var there = synced.all().first(where: { $0.address == address }), there.name != name else { return }
        there.name = name
        there.secret = nil
        try? synced.keep(there)
    }

    /// Saves what iCloud holds for the gateway saved at `generation` in place of what this
    /// device had for it. Returns false, having saved nothing, when that has changed since.
    func replace(with new: GatewayStore.Saved, for generation: Int) throws -> Bool {
        guard generation == self.generation else { return false }
        switch new {
        case .gateway(let gateway): try store.save(gateway)
        case .signedIn(let signIn): try store.save(signIn)
        case .nothing, .unreadable, .locked, .thisMac: return false
        }
        self.generation += 1
        return true
    }

    /// Switches the saved gateway to another address of the same Hermes install (e.g. LAN ↔ Tailscale),
    /// preserving the person's nickname, pending nickname removal, synced status, and any concurrently
    /// renewed refresh token.
    func switchAddress(to new: GatewayStore.Saved, for generation: Int) throws -> Bool {
        guard generation == self.generation else { return false }
        let nickname = store.nickname
        let standing = store.nicknameStanding
        let wasSynced = store.sharedAddress == store.address
        let newAddress: String
        switch new {
        case .gateway(let gateway):
            try store.save(gateway)
            newAddress = gateway.address
        case .signedIn(let signIn):
            let latest: SavedSignIn
            if case .signedIn(let current) = store.read() {
                latest = SavedSignIn(
                    address: signIn.address,
                    provider: current.provider,
                    username: current.username,
                    refreshToken: current.refreshToken
                )
            } else {
                latest = signIn
            }
            try store.save(latest)
            newAddress = latest.address
        case .nothing, .unreadable, .locked, .thisMac:
            return false
        }
        if nickname != nil || standing == .asked {
            store.setNickname(nickname, standing: standing)
        }
        if wasSynced { store.setSharedAddress(newAddress) }
        self.generation += 1
        return true
    }

    /// Saves a renewal of the sign-in saved at `generation`. Returns false, having saved
    /// nothing, when what is saved has changed since.
    @discardableResult
    func keep(_ signIn: SavedSignIn, for generation: Int) throws -> Bool {
        guard generation == self.generation else { return false }
        try store.save(signIn)
        return true
    }

    struct ThisMacSave {
        let previous: GatewayStore.Saved
        let nickname: String?
        let nicknameStanding: GatewayStore.NicknameStanding
        let generation: Int
    }

    @discardableResult
    func saveThisMac() throws -> ThisMacSave {
        let previous = store.read()
        let nickname = store.nickname
        let standing = store.nicknameStanding
        try store.saveThisMac()
        generation += 1
        return ThisMacSave(previous: previous, nickname: nickname, nicknameStanding: standing, generation: generation)
    }

    @discardableResult
    func undoThisMac(_ save: ThisMacSave) -> Bool {
        guard save.generation == generation else { return false }
        switch save.previous {
        case .thisMac:
            return true
        case .gateway(let gateway):
            do {
                try store.save(gateway)
                store.setNickname(save.nickname, standing: save.nicknameStanding)
                generation += 1
                return true
            } catch {
                store.forgetThisMac()
                generation += 1
                return false
            }
        case .signedIn(let signIn):
            do {
                try store.save(signIn)
                store.setNickname(save.nickname, standing: save.nicknameStanding)
                generation += 1
                return true
            } catch {
                store.forgetThisMac()
                generation += 1
                return false
            }
        case .nothing, .unreadable:
            store.forgetThisMac()
            generation += 1
            return true
        case .locked:
            return false
        }
    }

    func clear() throws {
        // Counted first: even if the Keychain refuses, the gateway has been left.
        generation += 1
        try store.clear()
    }
}

extension Bot {
    /// The face saved for this bot by this app, or a stable one made from its name.
    public var look: AvatarLook {
        if let saved = try? uiMeta["hermes-bot"]?["avatar"]?.decode(AvatarLook.self) { return saved }
        return isDefault ? .main : AvatarLook(seed: name)
    }

    /// Pinned to the top of the roster, by this app on any device.
    var isPinned: Bool {
        if case .bool(true)? = uiMeta["hermes-bot"]?["pinned"] { return true }
        return false
    }

    /// When the person marked this bot unread, by this app on any device; until looked at.
    var markedUnread: Date? {
        uiMeta["hermes-bot"]?["unread"]?.numberValue.map(Date.init(timeIntervalSince1970:))
    }

    /// How far this bot's chat has been read, as this app last noted on the gateway.
    var readThrough: Date? {
        uiMeta["hermes-bot"]?["read"]?.numberValue.map(Date.init(timeIntervalSince1970:))
    }
}
