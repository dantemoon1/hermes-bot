import CryptoKit
import Foundation
import os

struct PrivateRoute: Sendable, Equatable {
    let socket: UUID
    let installation: String?
}

/// Something the gateway told us without being asked: a streamed reply, a status change.
public struct GatewayEvent: Sendable, Equatable {
    public let type: String
    public let payload: JSONValue
    /// The live session the event belongs to. Nil for events about the gateway as a whole.
    public let sessionID: String?
    /// Set when this is not an event but a request from the gateway that waits for the app's
    /// answer (`type` is then its method and `payload` its params): the id to answer it by.
    public let requestID: JSONValue?
    var privateRoute: PrivateRoute?

    public init(type: String, payload: JSONValue, sessionID: String? = nil, requestID: JSONValue? = nil) {
        self.type = type
        self.payload = payload
        self.sessionID = sessionID
        self.requestID = requestID
    }
}

public enum GatewayError: Error, Sendable, Equatable {
    case notConnected
    /// The gateway refused the token, or a sign-in has ended. `gatewayUsesSignIn` is true
    /// when the gateway says it has sign-in turned on: a signed-in session, not a token, may
    /// be what it wants.
    case unauthorized(gatewayUsesSignIn: Bool)
    /// The socket failed or closed. The text names the kind of failure and never the address,
    /// which carries the token.
    case connectionLost(String)
    /// This gateway does not have the method. Hermes versions and ways of connecting differ
    /// in what they offer, so callers hide the feature rather than report a failure.
    case unsupported(method: String)
    /// The gateway answered the request with an error.
    case rejected(code: Int, message: String)
    case timedOut(method: String)
    /// The gateway answered, but not in the shape this method is known to return.
    case unexpectedReply(method: String)
}

/// One JSON-RPC connection to a Hermes gateway.
///
/// It does not reconnect. When the socket ends, every waiting request fails and every event
/// stream finishes; the owner decides whether to connect again.
public actor GatewayClient {
    private let endpoint: GatewayEndpoint
    private let credential: GatewayCredential
    private let session: URLSession
    /// Counts connects and disconnects, so a socket whose pass arrives after a disconnect
    /// is not opened.
    private var opens = 0
    private var socket: URLSessionWebSocketTask?
    private var checkingSocket: Task<Void, Never>?

    /// A socket can survive suspension without its route. One ping, only on
    /// return or a path change. Any incoming traffic proves the route works.
    public func checkAfterIdle() {
        guard let socket, checkingSocket == nil else { return }
        checkingSocket = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(7)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.checkExpired(socket)
        }
        socket.sendPing { [weak self, weak socket] error in
            guard error == nil, let socket else { return }
            Task { await self?.answered(socket) }
        }
    }

    private func checkExpired(_ task: URLSessionWebSocketTask) {
        guard !Task.isCancelled, socket === task, checkingSocket != nil else { return }
        ended(task, .connectionLost("Hermes didn’t answer."))
    }

    private func answered(_ task: URLSessionWebSocketTask) {
        guard socket === task else { return }
        checkingSocket?.cancel()
        checkingSocket = nil
    }
    /// The gateway said in its greeting that its newer session authority handles chats on
    /// this connection. That route wants some requests shaped differently.
    public private(set) var usesSessionAuthority = false
    /// The greeting has come on this socket, so which route chats take is known.
    private var isGreeted = false
    /// Whether the gateway keeps a bot's settings to that bot, once asked on this socket.
    var settingsPerBot: Bool?
    /// The bots each `profiles.list` answer on this client named, newest last, by number,
    /// whoever asked for it and whatever became of it (`noteListing`).
    var listingsHeard: [(number: Int, names: Set<String>)] = []
    var listingsCount = 0
    /// The gateway's own id for its install, as its last list of bots gave it (the same as
    /// `/api/status` gives). Nil from a Hermes that gives none.
    public internal(set) var installID: String? {
        didSet { installationSocket = sockets }
    }
    private var installationSocket = 0
    private var socketIdentity = UUID()
    var privateRoute: PrivateRoute { .init(socket: socketIdentity, installation: installID) }

    func permitsPrivateRequest(_ route: PrivateRoute?) async -> Bool {
        guard await connectionIsTrusted(), usesSessionAuthority, route == privateRoute, isConnected else { return false }
        if case .signedIn(let session) = credential {
            let login = await session.latest
            guard session.endpoint == endpoint, !login.userID.isEmpty,
                  login.userID == socketLogin?.user, login.provider == socketLogin?.provider else { return false }
        }
        return isConnected && usesSessionAuthority && route == privateRoute
    }
    /// Whether it has listed its bots to this client, so `installID` is its word.
    public internal(set) var installIsKnown = false
    /// Told the bots of each such answer as it is noted (`hearBotListings`).
    var listingHeard: (@Sendable (Int, Set<String>) -> Void)?
    /// Counts sockets opened, so what was found out on one is not kept for the next.
    private(set) var sockets = 0
    private var socketLogin: (provider: String, user: String)?
    private var awaitingGreeting: [CheckedContinuation<Void, Never>] = []
    /// Why the last socket ended, so a request made after a failed connect says what went wrong.
    private var lastFailure: GatewayError?
    public func macAccessKey() async -> String? {
        if case .signedIn(let session) = credential {
            let generation = sockets
            let login = await session.latest
            guard isConnected, generation == sockets, login.provider == socketLogin?.provider,
                  login.userID == socketLogin?.user else { return nil }
        }
        #if os(macOS)
        if case .tickets(let helper) = credential, let local = helper as? LocalHermes {
            // "This Mac" uses one-shot tickets and the port may change after a restart.
            let key = ["local-tickets", local.executablePath, installID ?? ""]
            guard let bytes = try? JSONEncoder().encode(key) else { return nil }
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        #endif
        guard let identity = await deviceIdentity(), identity.trusted else { return nil }
        return identity.key
    }

    private var isLoopbackMac: Bool {
        ["127.0.0.1", "localhost", "::1", "[::1]"].contains(endpoint.baseURL.host?.lowercased() ?? "")
    }
    var macTurns: [String: (session: String, profile: String, tool: MacTool, calls: Set<UUID>)] = [:]
    private var macJobs: [UUID: Task<Void, Never>] = [:]
    public func expireMacTool(_ id: String) {
        guard let old = macTurns.removeValue(forKey: id) else { return }
        for call in old.calls { macJobs.removeValue(forKey: call)?.cancel() }
    }

    var phoneTurns: [String: (session: String, profile: String, tool: PhoneTool, calls: Set<UUID>)] = [:]
    private var phoneJobs: [UUID: Task<Void, Never>] = [:]
    var phoneBrowserTurns: [String: (session: String, profile: String, tool: PhoneBrowserTool, calls: Set<UUID>)] = [:]
    private var phoneBrowserJobs: [UUID: Task<Void, Never>] = [:]
    private var phoneBrowserJobsByRequestID: [String: UUID] = [:]
    /// Active sudo-password prompt registered solely during a user-initiated `display.install`.
    private var displayInstallSudo: (id: UUID, socket: UUID, profileKey: String?, handler: @Sendable () async -> String?)?
    private var displayInstallSudoJob: Task<Void, Never>?

    func setDisplayInstallSudoHandler(_ handler: @escaping @Sendable () async -> String?) -> UUID {
        let id = UUID()
        displayInstallSudoJob?.cancel()
        displayInstallSudoJob = nil
        displayInstallSudo = (id, socketIdentity, nil, handler)
        return id
    }

    func bindDisplayInstallSudoProfileKey(_ id: UUID, profileKey: String) {
        guard var current = displayInstallSudo, current.id == id else { return }
        current.profileKey = profileKey
        displayInstallSudo = current
    }

    func clearDisplayInstallSudoHandler(_ id: UUID) {
        guard displayInstallSudo?.id == id else { return }
        displayInstallSudo = nil
        displayInstallSudoJob?.cancel()
        displayInstallSudoJob = nil
    }

    private func replyDisplayInstallSudo(
        _ answer: String?,
        registrationID: UUID,
        to id: JSONValue,
        on task: URLSessionWebSocketTask
    ) async {
        if displayInstallSudo?.id == registrationID {
            displayInstallSudoJob = nil
        }
        guard socket === task else { return }
        guard displayInstallSudo?.id == registrationID,
              await connectionIsTrusted(),
              socket === task,
              let answer, !answer.isEmpty else {
            return send(.result(.object(["value": .string("")])), to: id, on: task)
        }
        send(.result(.object(["value": .string(answer)])), to: id, on: task)
    }
    private let beforeOpenChatLock = OSAllocatedUnfairLock<(@Sendable (GatewayClient, String, String) async -> Void)?>(initialState: nil)
    /// Runs synchronously before any `openChat` sends `session.resume`, so preserved phone-tool
    /// grants are always restored before the gateway sees this viewer reattach.
    nonisolated public func setBeforeOpenChat(_ hook: (@Sendable (GatewayClient, String, String) async -> Void)?) {
        beforeOpenChatLock.withLock { $0 = hook }
    }
    func runBeforeOpenChat(session: String, profile: String) async {
        let hook = beforeOpenChatLock.withLock { $0 }
        await hook?(self, session, profile)
    }
    public func registerPhoneTool(_ tool: PhoneTool, session: String, profile: String) {
        let calls = phoneTurns[tool.id]?.calls ?? []
        phoneTurns[tool.id] = (session, profile, tool, calls)
    }
    public func expirePhoneTool(_ id: String) {
        guard let old = phoneTurns.removeValue(forKey: id) else { return }
        for call in old.calls { phoneJobs.removeValue(forKey: call)?.cancel() }
    }
    public func registerPhoneBrowserTool(_ tool: PhoneBrowserTool, session: String, profile: String) {
        let calls = phoneBrowserTurns[tool.id]?.calls ?? []
        phoneBrowserTurns[tool.id] = (session, profile, tool, calls)
    }
    public func expirePhoneBrowserTool(_ id: String) {
        guard let old = phoneBrowserTurns.removeValue(forKey: id) else { return }
        for call in old.calls {
            phoneBrowserJobs.removeValue(forKey: call)?.cancel()
            phoneBrowserJobsByRequestID = phoneBrowserJobsByRequestID.filter { $0.value != call }
        }
    }

    public func expireDeviceRead(_ id: String) { deviceReads[id] = nil }

    private var nextID = 0
    var deviceReads: [String: (session: String, profile: String, read: DeviceRead)] = [:]

    /// Scope local settings without exposing a token to the device store.
    public func deviceIdentity() async -> (key: String, account: String, trusted: Bool)? {
        let account: String, scope: [String]
        switch credential {
        case .tickets: return nil
        case .token(let token):
            guard !token.isEmpty else { return nil }
            account = "Token account"
            // Token is a server secret, so scoping by installID + token safely bridges
            // LAN and Tailscale addresses for the same gateway without allowing spoofing.
            let server: [String] = if let installID, !installID.isEmpty {
                ["install", installID]
            } else {
                ["endpoint", endpoint.baseURL.absoluteString]
            }
            scope = server + ["token", token]
        case .signedIn(let session):
            let login = await session.latest
            guard !login.userID.isEmpty else { return nil }
            account = login.userID
            // Signed-in accounts share no per-server secret in the key, so pin to the
            // server's origin as well as installID to prevent cross-server installID spoofing.
            scope = [endpoint.baseURL.absoluteString, installID ?? "", "login", login.provider, login.userID]
        }
        guard let data = try? JSONEncoder().encode(scope) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (digest, account, await connectionIsTrusted())
    }

    /// URL-independent scope for navigation-only Live Activity routes (`WorkRoute`).
    /// Unlike `deviceIdentity()`, this omits the server origin for signed-in accounts and
    /// does not require session authority so LAN ↔ Tailscale failover preserves active
    /// Live Activities on both current and older gateways. Never use this key to authorize
    /// permissions, Mac access, or wallet operations.
    public func liveActivityIdentity(knownInstall: String? = nil) async -> String? {
        let resolved = knownInstall ?? (installIsKnown ? installID : nil)
        guard let resolved, !resolved.isEmpty else { return nil }
        let scope: [String]
        switch credential {
        case .tickets:
            scope = ["live-work", "install", resolved, "tickets"]
        case .token(let token):
            guard !token.isEmpty else { return nil }
            scope = ["live-work", "install", resolved, "token", token]
        case .signedIn(let session):
            let login = await session.latest
            guard !login.userID.isEmpty else { return nil }
            if usesSessionAuthority {
                let generation = sockets
                guard isConnected, generation == sockets,
                      login.provider == socketLogin?.provider, login.userID == socketLogin?.user else { return nil }
            }
            scope = ["live-work", "install", resolved, "login", login.provider, login.userID]
        }
        guard let data = try? JSONEncoder().encode(scope) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether this connection may carry Mac access, the wallet and device reads: the same
    /// rule as for sending the token (`GatewayProbe.mayCarryToken`), asked again each time.
    public func connectionIsTrusted() async -> Bool {
        await GatewayProbe.mayCarryToken(to: endpoint)
    }

    /// Pin wallet operations to the installation and account that opened this socket.
    /// A later HTTP renewal can change the signed-in session's account.
    func walletIdentity(on generation: Int, profile: String) async throws -> String {
        guard await connectionIsTrusted(), isConnected, sockets == generation, usesSessionAuthority
        else { throw WalletError.unavailable }
        if installationSocket != generation { _ = try await listBots() }
        guard let installation = installID else { throw WalletError.unavailable }
        let key: String?
        switch credential {
        case .tickets:
            guard isLoopbackMac else { throw WalletError.unavailable }
            key = await macAccessKey()
        case .token, .signedIn:
            key = await deviceIdentity()?.key
            if case .signedIn(let session) = credential {
                let login = await session.latest
                guard session.endpoint == endpoint, login.provider == socketLogin?.provider,
                      login.userID == socketLogin?.user else { throw WalletError.unavailable }
            }
        }
        guard let key, installation == installID, installationSocket == generation,
              isConnected, sockets == generation, usesSessionAuthority,
              listingsHeard.last?.names.contains(profile) == true else { throw WalletError.unavailable }
        return key
    }

    /// Whoever owns this connection puts the bots' questions to the person, so the gateway is
    /// told this app answers requests (`answerQuestions()`).
    private var answersQuestions = false
    /// The telling of that on the socket now open, while it is under way or once done.
    private var advertising: Task<Void, Never>?
    /// The gateway does not know `client.capabilities` at all, so it is not asked again on
    /// this socket.
    private var advertisingIsUnknown = false
    /// The gateway said it can put a session authority's clarifying questions as one set.
    public private(set) var asksQuestionsTogether = false
    /// The gateway said it counts a "not shown here" decline of a window's request, rather
    /// than taking it as the answer.
    private var declinesNotShown = false
    private var pending: [Int: (method: String, continuation: CheckedContinuation<JSONValue, any Error>)] = [:]
    private var listeners: [UUID: AsyncStream<GatewayEvent>.Continuation] = [:]

    /// A session that keeps nothing: no cache and no cookies. Chats are private, and the
    /// shared session would store what it fetches in the shared URL cache.
    public static let privateSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // No request made on it is ever sent on to another address: each carries the token.
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    public init(endpoint: GatewayEndpoint, token: String, session: URLSession = GatewayClient.privateSession) {
        self.init(endpoint: endpoint, credential: .token(token), session: session)
    }

    public init(endpoint: GatewayEndpoint, credential: GatewayCredential, session: URLSession = GatewayClient.privateSession) {
        self.endpoint = endpoint
        self.credential = credential
        self.session = session
    }

    /// Creates a separate authenticated client targeting the same gateway endpoint and credential,
    /// used by long-polling relays so blocking RPCs never stall the primary interactive WebSocket.
    public func makeSiblingClient() -> GatewayClient {
        GatewayClient(endpoint: endpoint, credential: credential, session: session)
    }

    deinit {
        socket?.cancel(with: .goingAway, reason: nil)
        for listener in listeners.values { listener.finish() }
    }

    /// True from `connect()` until the socket ends, so also while it is still being opened.
    public var isConnected: Bool { socket != nil }

    /// Opens the socket. Does not wait for the gateway to answer; a refused or unreachable
    /// gateway shows up as the failure of every request until `connect()` or `disconnect()`
    /// is called again. With passes in place of a token, it waits for the pass; a second
    /// call while it waits joins the first.
    public func connect() async {
        guard socket == nil else { return }
        if let opening { return await opening.value }
        switch credential {
        case .token(let token):
            open(session.webSocketTask(with: endpoint.webSocketURL(token: token)))
        case .tickets(let source):
            lastFailure = nil
            opens += 1
            let thisOpen = opens
            let fetching = Task { [weak self] in
                let ticket = try? await source.ticket(.interactive, profile: nil)
                await self?.opened(thisOpen, with: ticket.map { .protocolName($0) })
            }
            opening = fetching
            await fetching.value
        case .signedIn(let signedIn):
            lastFailure = nil
            opens += 1
            let thisOpen = opens
            let fetching = Task { [weak self] in
                do {
                    let ticket = try await signedIn.socketTicket()
                    await self?.opened(thisOpen, with: .query(ticket.ticket, ticket.provider, ticket.userID))
                } catch {
                    // A session that can no longer be renewed is a refusal, not a lost line;
                    // and why else no pass was had is kept, to be said.
                    let failure = error as? GatewaySignIn.Failure
                    let why: GatewayError = switch failure {
                    case .expired: .unauthorized(gatewayUsesSignIn: true)
                    case .notPrivate: .rejected(code: 0, message: GatewayClient.notPrivate)
                    case .turnedAway: .rejected(code: 403, message: "The gateway turned the request away.")
                    default: .connectionLost("No pass")
                    }
                    await self?.opened(thisOpen, with: nil, failing: why)
                }
            }
            opening = fetching
            await fetching.value
        }
    }

    /// The fetching of a pass for a socket about to be opened, while it runs.
    private var opening: Task<Void, Never>?

    /// How a single-use pass is shown to the gateway when the socket is opened.
    private enum Pass {
        /// Hermes on the same Mac takes it as a second protocol name beside its own.
        case protocolName(String)
        /// A signed-in session's goes in the address, where it works once.
        case query(String, String, String)
    }

    /// Said when nothing was sent because the address is no longer a private one.
    public static let notPrivate = "This server isn't set up for a secure connection, so nothing was sent. Set up Tailscale or HTTPS on it."

    private func opened(_ thisOpen: Int, with pass: Pass?, failing: GatewayError = .connectionLost("No pass")) {
        // Disconnected while the pass was being fetched: that socket is not wanted.
        guard thisOpen == opens else { return }
        opening = nil
        guard let pass else {
            lastFailure = failing
            // As when a socket ends: nobody is left waiting on events that cannot come.
            for listener in listeners.values { listener.finish() }
            listeners.removeAll()
            return
        }
        switch pass {
        case .protocolName(let ticket):
            open(session.webSocketTask(with: endpoint.webSocketURL(), protocols: ["hermes-gateway-v1", "hermes-gateway-ticket." + ticket]))
        case .query(let ticket, let provider, let user):
            socketLogin = (provider, user)
            open(session.webSocketTask(with: endpoint.webSocketURL(ticket: ticket)))
        }
    }

    private func open(_ task: URLSessionWebSocketTask) {
        // The address carries the token, so the socket is never sent on to another one,
        // whatever session it was given.
        task.delegate = NoRedirects()
        // The greeting alone is tens of kilobytes and a chat history is far larger.
        task.maximumMessageSize = 32 * 1024 * 1024
        socket = task
        lastFailure = nil
        usesSessionAuthority = false
        asksQuestionsTogether = false
        declinesNotShown = false
        advertising = nil
        advertisingIsUnknown = false
        isGreeted = false
        settingsPerBot = nil
        sockets += 1
        socketIdentity = UUID()
        DiagnosticLog.shared.record(.gateway, "ws open (#\(sockets))")
        task.resume()
        Task { [weak self] in
            do {
                while true {
                    let message = try await task.receive()
                    guard let self else { return task.cancel() }
                    await self.handle(message, from: task)
                }
            } catch {
                guard let self else { return }
                await self.ended(task, await self.diagnose(error, task))
            }
        }
    }

    public func disconnect() {
        opens += 1
        opening?.cancel()
        opening = nil
        if let task = socket { ended(task, .notConnected) }
        // With no socket there may still be a remembered failure and waiting subscribers.
        lastFailure = nil
        for listener in listeners.values { listener.finish() }
        listeners.removeAll()
    }

    /// Structured JSON-RPC refusal carried internally so callers that read `error.data.reason`
    /// need not guess from message text, while `request(...)` keeps throwing `GatewayError`.
    struct Rejection: Error {
        let code: Int
        let reason: String?
        let message: String
        /// `error.data.admitted` where the gateway gave it: false says nothing of the
        /// request was taken in.
        var admitted: Bool? = nil
    }

    /// Calls a gateway method and returns its result. Cancelling the calling task abandons the
    /// request at once; the gateway may still act on it.
    public func request(
        _ method: String,
        _ params: JSONValue = .object([:]),
        timeout: Duration = .seconds(30)
    ) async throws -> JSONValue {
        do {
            return try await sendRequest(method, params, timeout: timeout)
        } catch let rejection as Rejection {
            throw GatewayError.rejected(code: rejection.code, message: rejection.message)
        }
    }

    /// Calls a gateway method, throwing `Rejection` with `error.data.reason` on a non-`-32601`
    /// JSON-RPC refusal.
    func requestWithReason(
        _ method: String,
        _ params: JSONValue = .object([:]),
        timeout: Duration = .seconds(30)
    ) async throws -> JSONValue {
        try await sendRequest(method, params, timeout: timeout)
    }

    private func requestTimedOut(_ id: Int, method: String, on task: URLSessionWebSocketTask) {
        fail(id, GatewayError.timedOut(method: method))
        if socket === task { checkAfterIdle() }
    }

    private func sendRequest(
        _ method: String,
        _ params: JSONValue,
        timeout: Duration
    ) async throws -> JSONValue {
        try Task.checkCancellation()
        if method == "session.resume",
           let sessionID = params["session_id"]?.stringValue,
           let profile = params["profile"]?.stringValue {
            await runBeforeOpenChat(session: sessionID, profile: profile)
            try Task.checkCancellation()
        }
        guard let socket else { throw lastFailure ?? .notConnected }
        nextID += 1
        let id = nextID
        let frame: JSONValue = .object([
            "jsonrpc": .string("2.0"), "id": .number(Double(id)),
            "method": .string(method), "params": params,
        ])
        let text = String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)

        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.requestTimedOut(id, method: method, on: socket)
        }
        defer { timer.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = (method, continuation)
                // The handler below may have run before the line above; catch that here.
                if Task.isCancelled { return fail(id, CancellationError()) }
                Task {
                    do {
                        try await socket.send(.string(text))
                    } catch {
                        // A socket that cannot send is dead; say so now rather than leave it
                        // looking connected until the receive side notices.
                        let reason = await self.diagnose(error, socket)
                        self.ended(socket, reason)
                        self.fail(id, reason)
                    }
                }
            }
        } onCancel: {
            Task { await self.fail(id, CancellationError()) }
        }
    }

    /// Events from now until the connection ends. Each caller gets its own stream. Subscribe
    /// before `connect()` to see the gateway's greeting. After a connection has failed, the
    /// stream is already finished until `connect()` or `disconnect()` is called.
    public func events() -> AsyncStream<GatewayEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: GatewayEvent.self)
        guard socket != nil || lastFailure == nil else {
            continuation.finish()
            return stream
        }
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeListener(id) }
        }
        return stream
    }

    private func removeListener(_ id: UUID) {
        listeners[id] = nil
    }

    private func handle(_ message: URLSessionWebSocketTask.Message, from task: URLSessionWebSocketTask) async {
        // A frame still queued from a socket we have left must not reach its replacement.
        guard socket === task else { return }
        answered(task)
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return
        }
        guard let frame = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }

        if frame["method"]?.stringValue == "event" {
            guard let type = frame["params"]?["type"]?.stringValue else { return }
            if type == "gateway.ready" {
                usesSessionAuthority = frame["params"]?["payload"]?["session_authority"] == .bool(true)
                isGreeted = true
                if answersQuestions { advertise() }
                greetingSettled()
            } else if type == "request.cancel",
                      let cancelledID = frame["params"]?["payload"]?["id"]?.stringValue,
                      let call = phoneBrowserJobsByRequestID.removeValue(forKey: cancelledID) {
                phoneBrowserJobs.removeValue(forKey: call)?.cancel()
            }
            let event = GatewayEvent(
                type: type, payload: frame["params"]?["payload"] ?? .null,
                sessionID: frame["params"]?["session_id"]?.stringValue)
            for listener in listeners.values { listener.yield(event) }
        } else if let method = frame["method"]?.stringValue, let id = frame["id"], id != .null,
                  frame["result"] == nil, frame["error"] == nil {
            // A request from the gateway, waiting on an answer from us.
            let params = frame["params"] ?? .object([:])
            if method == "plugin.request", params["plugin"] == .string("hermie-device"), params["name"] == .string("mac") {
                guard let body = params["payload"], let key = body["id"]?.stringValue,
                      let turn = macTurns[key], turn.session == params["session_id"]?.stringValue,
                      turn.profile == body["profile"]?.stringValue else {
                    return send(.error(code: 4404, message: "No matching turn."), to: id, on: task)
                }
                guard let raw = body["call"]?.stringValue, let call = UUID(uuidString: raw),
                      let source = body["source"]?.stringValue,
                      !turn.calls.contains(call), macJobs[call] == nil, turn.calls.count < 256 else {
                    return send(.result(.object(["ok": .bool(false)])), to: id, on: task)
                }
                let request = MacToolRequest(
                    source: source,
                    query: body["query"]?.stringValue ?? "",
                    start: body["start"]?.stringValue,
                    end: body["end"]?.stringValue,
                    limit: body["limit"]?.intValue,
                    filter: body["filter"]?.stringValue,
                    cwd: body["cwd"]?.stringValue,
                    timeout: body["timeout"]?.intValue,
                    action: body["action"]?.stringValue,
                    payload: body["payload"],
                    call: call
                )
                macTurns[key]?.calls.insert(call)
                macJobs[call] = Task {
                    defer { macJobs[call] = nil }
                    let answer = await turn.tool.execute(request)
                    guard socket === task else { return }
                    guard macTurns[key] != nil, !Task.isCancelled, let answer,
                          answer.utf8.count <= MacTool.maxAnswerBytes else {
                        return send(.result(.object(["ok": .bool(false)])), to: id, on: task)
                    }
                    send(.result(.object(["ok": .bool(true), "value": .object([
                        "call": .string(raw), "answer": .string(answer)
                    ])])), to: id, on: task)
                }
                return
            }
            if method == "plugin.request", params["plugin"] == .string("hermie-device"), params["name"] == .string("phone") {
                guard let body = params["payload"], let key = body["id"]?.stringValue,
                      let turn = phoneTurns[key], turn.session == params["session_id"]?.stringValue,
                      turn.profile == body["profile"]?.stringValue else {
                    return send(.error(code: 4404, message: "No matching turn."), to: id, on: task)
                }
                guard let raw = body["call"]?.stringValue, let call = UUID(uuidString: raw),
                      let source = body["source"]?.stringValue,
                      !turn.calls.contains(call), phoneJobs[call] == nil, turn.calls.count < 256 else {
                    return send(.result(.object(["ok": .bool(false)])), to: id, on: task)
                }
                let request = PhoneToolRequest(
                    source: source,
                    query: body["query"]?.stringValue ?? "",
                    start: body["start"]?.stringValue,
                    end: body["end"]?.stringValue,
                    limit: body["limit"]?.intValue,
                    filter: body["filter"]?.stringValue,
                    action: body["action"]?.stringValue,
                    payload: body["payload"],
                    call: call
                )
                phoneTurns[key]?.calls.insert(call)
                phoneJobs[call] = Task {
                    defer { phoneJobs[call] = nil }
                    let answer = await turn.tool.execute(request)
                    guard socket === task else { return }
                    guard phoneTurns[key] != nil, !Task.isCancelled, let answer,
                          answer.utf8.count <= PhoneTool.maxAnswerBytes else {
                        return send(.result(.object(["ok": .bool(false)])), to: id, on: task)
                    }
                    send(.result(.object(["ok": .bool(true), "value": .object([
                        "call": .string(raw), "answer": .string(answer)
                    ])])), to: id, on: task)
                }
                return
            }
            if method == "plugin.request", params["plugin"] == .string("hermie-device"), params["name"] == .string("phone_browser") {
                guard let body = params["payload"], let key = body["id"]?.stringValue,
                      let turn = phoneBrowserTurns[key], let sessionID = params["session_id"]?.stringValue,
                      turn.session == sessionID,
                      let profile = body["profile"]?.stringValue,
                      turn.profile == profile else {
                    return send(.error(code: 4404, message: "No matching turn."), to: id, on: task)
                }
                guard let raw = body["call"]?.stringValue, let call = UUID(uuidString: raw),
                      let action = body["action"]?.stringValue,
                      !turn.calls.contains(call), phoneBrowserJobs[call] == nil, turn.calls.count < 512 else {
                    return send(.result(.object(["ok": .bool(false)])), to: id, on: task)
                }
                let request = PhoneBrowserRequest(
                    action: action,
                    url: body["url"]?.stringValue,
                    ref: body["ref"]?.stringValue,
                    text: body["text"]?.stringValue,
                    key: body["key"]?.stringValue,
                    direction: body["direction"]?.stringValue,
                    clear: body["clear"]?.boolValue ?? true,
                    submit: body["submit"]?.boolValue ?? false,
                    waitMs: body["wait_ms"]?.intValue,
                    sessionID: sessionID,
                    profile: profile,
                    call: call
                )
                phoneBrowserTurns[key]?.calls.insert(call)
                let requestIDKey = id.stringValue ?? id.intValue.map(String.init)
                if let requestIDKey {
                    phoneBrowserJobsByRequestID[requestIDKey] = call
                }
                phoneBrowserJobs[call] = Task {
                    defer {
                        phoneBrowserJobs[call] = nil
                        if let requestIDKey, phoneBrowserJobsByRequestID[requestIDKey] == call {
                            phoneBrowserJobsByRequestID[requestIDKey] = nil
                        }
                    }
                    let answer = await turn.tool.execute(request)
                    guard socket === task else { return }
                    guard phoneBrowserTurns[key] != nil, !Task.isCancelled, let answer,
                          answer.utf8.count <= PhoneBrowserTool.maxAnswerBytes else {
                        return send(.result(.object(["ok": .bool(false)])), to: id, on: task)
                    }
                    send(.result(.object(["ok": .bool(true), "value": .object([
                        "call": .string(raw), "answer": .string(answer)
                    ])])), to: id, on: task)
                }
                return
            }
            if method == "plugin.request", params["plugin"] == .string("hermie-device"), params["name"] == .string("read") {
                guard let key = params["payload"]?["id"]?.stringValue,
                      let pending = deviceReads[key], pending.session == params["session_id"]?.stringValue,
                      pending.profile == params["payload"]?["profile"]?.stringValue,
                      pending.read.policy == params["payload"]?["policy"] else {
                    return send(.error(code: 4404, message: "No matching request."), to: id, on: task)
                }
                deviceReads[key] = nil
                Task {
                    let answer = await pending.read.take()
                    guard socket === task else { return }
                    guard let answer, !answer.isEmpty, answer.utf8.count <= 4096 else {
                        return send(.result(.object(["ok": .bool(false)])), to: id, on: task)
                    }
                    send(.result(.object(["ok": .bool(true), "value": .object([
                        "id": .string(key), "answer": .string(answer)
                    ])])), to: id, on: task)
                }
                return
            }
            if method == "display.install.sudo", let active = displayInstallSudo, active.socket == socketIdentity {
                let incomingKey = params["profile_key"]?.stringValue
                if let expectedKey = active.profileKey, incomingKey != expectedKey {
                    return send(.result(.object(["value": .string("")])), to: id, on: task)
                }
                let registrationID = active.id
                guard await connectionIsTrusted(), socket === task, displayInstallSudo?.id == registrationID else {
                    return send(.result(.object(["value": .string("")])), to: id, on: task)
                }
                displayInstallSudoJob?.cancel()
                displayInstallSudoJob = Task { [weak self] in
                    let answer = await active.handler()
                    guard let self else { return }
                    await self.replyDisplayInstallSudo(answer, registrationID: registrationID, to: id, on: task)
                }
                return
            }
            switch IncomingRequest.read(method: method, id: id, params: params, declinesNotShown: declinesCount, authority: usesSessionAuthority) {
            case .leaveOpen: return
            case .reply(let reply):
                send(reply, to: id, on: task)
            case .ask(let question):
                let route = privateRoute
                if question.isPrivateRequest {
                    guard await permitsPrivateRequest(route), socket === task else {
                        return send(.error(code: IncomingRequest.notShownCode, message: "Private request unavailable."), to: id, on: task)
                    }
                }
                // Nobody here to put it to: said at once, rather than left to its deadline.
                guard answersQuestions, !listeners.isEmpty else {
                    return send(.error(code: question.declineCode, message: "Nothing in Hermie can show this question now."), to: id, on: task)
                }
                var event = GatewayEvent(type: method, payload: params, sessionID: question.sessionID, requestID: id)
                if question.isPrivateRequest { event.privateRoute = route }
                for listener in listeners.values { listener.yield(event) }
            }
        } else if frame["method"] == nil, frame["result"] != nil || (frame["error"] ?? .null) != .null,
                  let id = frame["id"]?.numberValue.flatMap(Int.init(exactly:)),
                  let (method, continuation) = pending.removeValue(forKey: id) {
            // Only a real reply may use up a waiting request: no method, and a result or error.
            if let error = frame["error"], error != .null {
                let code = error["code"]?.numberValue.flatMap(Int.init(exactly:)) ?? 0
                let message = error["message"]?.stringValue ?? "The gateway reported an error."
                let reason = error["data"]?["reason"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                // -32601 is JSON-RPC's "method not found".
                continuation.resume(throwing: code == -32601 ? GatewayError.unsupported(method: method) : Rejection(
                    code: code,
                    reason: reason,
                    message: message,
                    admitted: error["data"]?["admitted"].flatMap { if case .bool(let value) = $0 { value } else { nil } }
                ))
            } else {
                continuation.resume(returning: frame["result"] ?? .null)
            }
        }
    }

    /// Says this connection answers the gateway's requests. Until it is said, the gateway's
    /// older route treats every question as unanswered at once (and the bot does without);
    /// once said, every question must get an answer, which the owner sees to. Said again on
    /// each socket, after its greeting.
    public func answerQuestions() {
        answersQuestions = true
        if isGreeted, socket != nil, advertising == nil, !advertisingIsUnknown { advertise() }
    }

    private func advertise(timeout: Duration = .seconds(30)) {
        let onSocket = sockets
        advertising = Task { [weak self] in
            guard let self else { return }
            do {
                let said = try await self.declareCapabilities(on: onSocket, timeout: timeout)
                await self.advertised(said, on: onSocket)
            } catch {
                await self.advertised(nil, on: onSocket, unknown: (error as? GatewayError).map { if case .unsupported = $0 { true } else { false } } ?? false)
            }
        }
    }

    /// The label the session authority stamps on each admission. `version` names what this
    /// build renders. The hermie-device plugin reads `cards-1` for the original
    /// formats, `actions-1` for calendar and reservations, `orders-1` for checkout and
    /// `wallet-1` for saved card and shipping forms.
    /// A self-declared label: it selects guidance and grants nothing.
    #if os(iOS)
    private static let deviceTag = "dev-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
    private static let formats = "cards-1+actions-1+orders-1+wallet-1+phone-1+pbrowser-1+\(deviceTag)"
    #else
    private static let formats = "cards-1+actions-1+orders-1+wallet-1"
    #endif
    static let clientLabel: JSONValue = .object(["name": .string("hermie"), "version": .string(formats)])

    private func declareCapabilities(on onSocket: Int, timeout: Duration) async throws -> JSONValue {
        guard sockets == onSocket else { throw CancellationError() }
        // A shared chat can switch clients between turns. The authority stamps
        // each admission with its submitting client. Leave out kind, which can
        // also change how the gateway handles staged attachments.
        if usesSessionAuthority {
            do {
                return try await request("client.capabilities", .object([
                    "server_requests": .bool(true), "client": Self.clientLabel
                ]), timeout: timeout)
            } catch GatewayError.rejected {
                // Older authorities can reject unknown fields. Preserve approvals.
                guard sockets == onSocket else { throw CancellationError() }
            }
        }
        return try await request("client.capabilities", .object(["server_requests": .bool(true)]), timeout: timeout)
    }

    /// What came of saying it on socket number `onSocket`; nothing, if another socket has
    /// opened since, so a late failure never undoes what the new socket said.
    private func advertised(_ result: JSONValue?, on onSocket: Int, unknown: Bool = false) {
        guard onSocket == sockets else { return }
        // Not said after all: it can be said again on this socket, unless the gateway does
        // not know the method at all.
        if result == nil {
            advertising = nil
            advertisingIsUnknown = unknown
        }
        asksQuestionsTogether = result?["canonical_clarify_batch"] == .bool(true)
        declinesNotShown = result?["declines_not_shown"] == .bool(true)
    }

    /// Keep the negotiated legacy behavior for window-specific requests.
    /// Vault requests have separate rules, including on session resume.
    private var declinesCount: Bool { declinesNotShown && !usesSessionAuthority }

    /// The questions waiting in a chat's snapshot (`session.resume`), each read once: one
    /// that is not put to the person is answered now, as it would have been had it come live,
    /// and the rest are returned to be shown. An entry that names no chat is taken as this one's.
    func takeWaiting(in snapshot: JSONValue, sessionID: String) async -> [BotQuestion] {
        let route = privateRoute
        var found: [BotQuestion] = []
        if case .array(let open)? = snapshot["open_requests"] {
            for entry in open {
                guard let method = entry["method"]?.stringValue, let id = entry["id"], id != .null else { continue }
                var params = entry["params"] ?? .object([:])
                if params["session_id"]?.stringValue?.isEmpty != false, case .object(var fields) = params {
                    fields["session_id"] = .string(sessionID)
                    params = .object(fields)
                }
                switch IncomingRequest.read(method: method, id: id, params: params, declinesNotShown: declinesCount, authority: usesSessionAuthority) {
                case .leaveOpen: continue
                case .ask(var question):
                    if question.isPrivateRequest {
                        guard question.sessionID == sessionID, await permitsPrivateRequest(route) else {
                            if let socket, privateRoute == route {
                                send(.error(code: question.declineCode, message: "Private request unavailable."), to: id, on: socket)
                            }
                            continue
                        }
                        question.privateRoute = route
                    }
                    found.append(question)
                case .reply(let reply): if let socket { send(reply, to: id, on: socket) }
                }
            }
        }
        if case .array(let prompts)? = snapshot["prompts"] {
            found += prompts.compactMap { BotQuestion(prompt: $0, sessionID: sessionID) }
        }
        // A connection card still open, with the gateway's own deadline.
        if let pending = snapshot["pending_connection"], let connection = ConnectionRequest(payload: pending) {
            found.append(BotQuestion(id: connection.opID, sessionID: sessionID, route: .connection, kind: .connection(connection)))
        }
        return found
    }

    /// The same as `decline`, from outside the client's own thread of work.
    public nonisolated func declineSoon(_ question: BotQuestion) {
        Task { await self.decline(question) }
    }

    /// Says to the gateway that a question it put cannot be shown here after all (its chat
    /// was never opened in this app), so the bot is not left waiting for its deadline. A
    /// session authority's prompt is not a request and cannot be refused; it waits its own.
    public func decline(_ question: BotQuestion) {
        guard case .request(let id) = question.route, let socket else { return }
        guard !question.isPrivateRequest || question.privateRoute == privateRoute else { return }
        send(.error(code: question.declineCode, message: "Nothing in Hermie can show this question now."), to: id, on: socket)
    }

    /// Waits until the gateway has been told this app answers requests, so a chat opened
    /// after it is one whose questions come here.
    /// A telling that failed on the socket now open (a refusal, or no answer in time) is
    /// tried again, twice at most, before the chat is opened: a chat opened while the
    /// gateway thinks nobody here answers has its questions treated as unanswered at once.
    /// A socket opened meanwhile is waited on afresh: its greeting, and the telling it starts.
    /// Retries are given a short wait each, so a gateway that does not answer at all holds
    /// up the opening little longer than before.
    func questionsAdvertised() async {
        var retries = 0
        var retriesOn = sockets
        while true {
            _ = await interfaceKindOnceGreeted()
            await advertising?.value
            // A new socket is a new telling, with its own retries.
            if retriesOn != sockets {
                retriesOn = sockets
                retries = 0
            }
            guard answersQuestions, advertising == nil, isGreeted, socket != nil, !advertisingIsUnknown,
                  retries < Self.advertiseRetries else { return }
            retries += 1
            let onSocket = sockets
            try? await Task.sleep(for: .milliseconds(150 * retries))
            guard onSocket == sockets, advertising == nil, socket != nil, isGreeted, !advertisingIsUnknown else { continue }
            advertise(timeout: .seconds(5))
        }
    }

    static let advertiseRetries = 2

    /// Answers a request from the gateway. The gateway does not reply to an answer.
    func respond(to id: JSONValue, with result: JSONValue) async throws {
        guard let socket else { throw lastFailure ?? .notConnected }
        try await sendFrame(.object(["jsonrpc": .string("2.0"), "id": id, "result": result]), on: socket)
    }

    private func send(_ reply: ImmediateReply, to id: JSONValue, on task: URLSessionWebSocketTask) {
        let frame: JSONValue = switch reply {
        case .result(let result): .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
        case .error(let code, let message): .object(["jsonrpc": .string("2.0"), "id": id, "error": .object([
            "code": .number(Double(code)), "message": .string(message),
        ])])
        }
        Task { try? await sendFrame(frame, on: task) }
    }

    private func sendFrame(_ frame: JSONValue, on task: URLSessionWebSocketTask) async throws {
        let text = String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)
        do {
            try await task.send(.string(text))
        } catch {
            let reason = await diagnose(error, task)
            ended(task, reason)
            throw reason
        }
    }

    private func fail(_ id: Int, _ error: any Error) {
        pending.removeValue(forKey: id)?.continuation.resume(throwing: error)
    }

    /// The socket is gone: nothing sent on it will be answered.
    private func ended(_ task: URLSessionWebSocketTask, _ reason: GatewayError) {
        guard socket === task else { return }
        if reason != .notConnected {
            let wsReason = Self.classifyDisconnect(reason, closeCode: task.closeCode)
            Telemetry.shared.record(.wsDisconnect(wsReason))
            DiagnosticLog.shared.record(.gateway, "ws disconnect: \(wsReason.rawValue)")
        } else {
            DiagnosticLog.shared.record(.gateway, "ws disconnect: clean")
        }
        answered(task)
        socket = nil
        for id in Array(macTurns.keys) { expireMacTool(id) }
        for id in Array(phoneTurns.keys) { expirePhoneTool(id) }
        for id in Array(phoneBrowserTurns.keys) { expirePhoneBrowserTool(id) }
        deviceReads.removeAll()
        displayInstallSudo = nil
        displayInstallSudoJob?.cancel()
        displayInstallSudoJob = nil
        lastFailure = reason == .notConnected ? nil : reason
        task.cancel(with: .goingAway, reason: nil)
        for waiting in pending.values { waiting.continuation.resume(throwing: reason) }
        pending.removeAll()
        greetingSettled()
        for listener in listeners.values { listener.finish() }
        listeners.removeAll()
    }

    private static func classifyDisconnect(
        _ reason: GatewayError,
        closeCode: URLSessionWebSocketTask.CloseCode
    ) -> TelemetryEvent.WSDisconnectReason {
        switch reason {
        case .unauthorized:
            return .auth
        case .timedOut:
            return .timeout
        case .connectionLost(let detail):
            if detail.contains("-1001") { return .timeout }
            if closeCode != .invalid && closeCode != .normalClosure { return .serverClosed }
            if detail.contains("NSURLErrorDomain") || detail.contains("NSPOSIXErrorDomain") || detail.contains("HTTP ") {
                return .network
            }
            return .other
        default:
            return .other
        }
    }

    /// Why a socket failed. For a refused handshake this asks the gateway, without
    /// credentials, whether it has sign-in turned on, so the caller can say so.
    private func diagnose(_ error: any Error, _ task: URLSessionWebSocketTask) async -> GatewayError {
        if let error = error as? GatewayError { return error }
        if let status = (task.response as? HTTPURLResponse)?.statusCode, status == 401 || status == 403 {
            // Signed in, the socket was opened with a pass that works once and for half a
            // minute: one not taken (used, run out, or lost when the gateway restarted)
            // says nothing about the sign-in. Another is fetched at the next try.
            if case .signedIn = credential { return .connectionLost("Pass not taken") }
            // Confirm via /api/status that a gateway actually answered (and didn't drop out
            // behind a restarting proxy/container). A 5xx or dead status endpoint means the
            // handshake 401/403 was transient, not a confirmed token refusal.
            switch await probeStatusForAuth() {
            case .reachable(let usesSignIn): return .unauthorized(gatewayUsesSignIn: usesSignIn)
            case .authRefused: return .unauthorized(gatewayUsesSignIn: false)
            case .unreachable: return .connectionLost("HTTP \(status)")
            }
        }
        let error = error as NSError
        return .connectionLost("\(error.domain) \(error.code)")
    }

    /// Puts on a request whatever opens the gateway for it: the token, a pass for this one
    /// request, or a signed-in session's access token. Returns that access token when signed
    /// in, so a refusal can be answered by renewing it.
    private func sign(_ request: inout URLRequest, forBot profile: String?) async throws -> String? {
        var sentWith: String?
        switch credential {
        case .token(let token):
            request.setValue(token, forHTTPHeaderField: "X-Hermes-Session-Token")
        case .tickets(let source):
            // One pass for this one request, for the bot it is about.
            let ticket: String
            do {
                ticket = try await source.ticket(.http, profile: profile)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw GatewayError.connectionLost("No pass")
            }
            request.setValue(ticket, forHTTPHeaderField: "X-Hermes-Gateway-Ticket")
        case .signedIn(let signedIn):
            do {
                let token = try await signedIn.accessToken()
                sentWith = token
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            } catch is CancellationError {
                throw CancellationError()
            } catch GatewaySignIn.Failure.expired {
                throw GatewayError.unauthorized(gatewayUsesSignIn: true)
            } catch GatewaySignIn.Failure.notPrivate {
                throw GatewayError.rejected(code: 0, message: GatewayClient.notPrivate)
            } catch {
                throw GatewayError.connectionLost("No session")
            }
        }
        return sentWith
    }

    /// What this app tells the gateway it is when it opens a chat. Hermes tells the bot
    /// what kind of interface it is talking through, and with nothing said takes it for
    /// its terminal one, where the bot is told there is no way to send a file. Said to be
    /// Hermes's graphical chat, the bot is told it can hand files over with `MEDIA:` and
    /// that Markdown is shown.
    /// Which of Hermes's two names says so depends on the route chats take. Where its
    /// session authority handles them, the name is "gui" (the only one that route takes)
    /// and it is turned into the bot's "desktop" surface. On the older route the name is
    /// passed to the bot's agent as it stands, and "desktop" is the one that has a
    /// description: "gui" there would leave the bot told nothing and not counted as being
    /// read by a person.
    public var interfaceKind: String { usesSessionAuthority ? "gui" : "desktop" }

    /// The same, once the gateway's greeting on this socket has said which route chats
    /// take: a request made straight after connecting would otherwise go by the older
    /// route's name before the gateway had said otherwise. Not waited for for ever: a
    /// socket that ends, or says nothing for a while, is answered as things stand.
    func interfaceKindOnceGreeted() async -> String {
        await sessionAuthorityOnceGreeted() ? "gui" : "desktop"
    }

    /// Whether the session authority handles chats, once the greeting has said.
    public func sessionAuthorityOnceGreeted() async -> Bool {
        if !isGreeted, socket != nil {
            let waited = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                await self?.greetingSettled()
            }
            await withCheckedContinuation { awaitingGreeting.append($0) }
            waited.cancel()
        }
        return usesSessionAuthority
    }

    private func greetingSettled() {
        let waiting = awaitingGreeting
        awaitingGreeting = []
        for one in waiting { one.resume() }
    }

    /// A file on the gateway that a bot handed over, with what kind it is.
    public struct File: Sendable, Equatable {
        public let data: Data
        /// Its kind as the gateway says it, such as "image/png".
        public let type: String
        public let name: String

        public init(data: Data, type: String, name: String) {
            self.data = data
            self.type = type
            self.name = name
        }
    }

    /// Reads a file a bot handed over in its chat. `path` is as the bot wrote it; the
    /// gateway decides whether it may be read. Nothing larger than `limit` bytes is taken.
    /// `chat` is the chat it was handed over in, when known: the gateway then reads the
    /// path as that chat's bot wrote it. Which files may be read at all is the gateway's
    /// to decide (its own boundary and its list of sensitive files), not this app's.
    public func file(at path: String, forBot profile: String, inChat chat: String? = nil, limit: Int = 30_000_000) async throws -> File {
        try await file(at: path, forBot: profile, inChat: chat, limit: limit, afterRenewing: false)
    }

    private func file(at path: String, forBot profile: String, inChat chat: String?, limit: Int, afterRenewing: Bool) async throws -> File {
        // The route that knows whose file it is: Hermes's other one takes no bot or chat.
        var components = URLComponents(url: endpoint.url(path: "/api/fs/download"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "profile", value: profile)]
            + (chat.map { [URLQueryItem(name: "session_id", value: $0)] } ?? [])
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: components.url!)
        let sentWith = try await sign(&request, forBot: profile)
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // Taken in as it arrives, off this client's own thread of work, and stopped the
        // moment it is too large: the rest is not left arriving.
        let got = try await LimitedDownload.run(request, limit: limit)
        switch got.status {
        case 200: break
        case 404: throw GatewayError.rejected(code: 404, message: "This file is no longer on the gateway.")
        case 413: throw GatewayError.rejected(code: 413, message: Self.tooLarge)
        case 401:
            // Signed in, and the token was not taken: renewed once, as for any other read.
            // Only that: a file the gateway keeps to itself is a 403, and renewing for
            // each of those would spend a session to no purpose.
            if case .signedIn(let signedIn) = credential, let sentWith, !afterRenewing {
                do {
                    try await signedIn.renew(replacing: sentWith)
                } catch is CancellationError {
                    throw CancellationError()
                } catch GatewaySignIn.Failure.expired {
                    throw GatewayError.unauthorized(gatewayUsesSignIn: true)
                } catch GatewaySignIn.Failure.notPrivate {
                    throw GatewayError.rejected(code: 0, message: GatewayClient.notPrivate)
                } catch {
                    throw GatewayError.connectionLost("No session")
                }
                return try await file(at: path, forBot: profile, inChat: chat, limit: limit, afterRenewing: true)
            }
            if case .token = credential { throw GatewayError.unauthorized(gatewayUsesSignIn: false) }
            throw GatewayError.rejected(code: 403, message: "The gateway wouldn't give this file.")
        case 403: throw GatewayError.rejected(code: 403, message: "The gateway wouldn't give this file.")
        case let status: throw GatewayError.connectionLost("HTTP \(status)")
        }
        return File(data: got.data, type: got.type, name: got.name ?? (path as NSString).lastPathComponent)
    }

    static let tooLarge = "This file is too large to show here."

    /// Reads from the gateway's HTTP API with the token. Returns nil when the gateway has
    /// nothing at that address. `method` names the read in errors.
    func get(_ path: String, query: [String: String], as method: String) async throws -> JSONValue? {
        try await sendHTTP("GET", path, query: query, as: method)
    }

    /// Sends an HTTP request to the gateway's REST API, signing it with the configured
    /// credential and renewing signed-in access tokens once on refusal.
    func sendHTTP(
        _ httpMethod: String,
        _ path: String,
        query: [String: String] = [:],
        body: JSONValue? = nil,
        profile: String? = nil,
        as method: String,
        timeout: TimeInterval = 30,
        afterRenewing: Bool = false
    ) async throws -> JSONValue? {
        let sentWith: String?
        var components = URLComponents(url: endpoint.url(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // URLComponents leaves "+" unescaped, which a server reads as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = httpMethod
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        sentWith = try await sign(&request, forBot: profile ?? query["profile"])
        request.timeoutInterval = timeout
        // Never answered from a cache, even if the caller passed a session that has one.
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: NoRedirects())
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw GatewayError.timedOut(method: method)
        } catch {
            let error = error as NSError
            throw GatewayError.connectionLost("\(error.domain) \(error.code)")
        }

        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        func errorDetail() -> String? {
            guard !data.isEmpty, let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
            if let message = decoded["detail"]?.stringValue, !message.isEmpty { return message }
            if let message = decoded["detail"]?["message"]?.stringValue, !message.isEmpty { return message }
            if let message = decoded["error"]?.stringValue, !message.isEmpty { return message }
            return nil
        }

        switch statusCode {
        case 200, 201, 204:
            if statusCode == 204 || data.isEmpty { return .object([:]) }
            guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                throw GatewayError.unexpectedReply(method: method)
            }
            return value
        case 404:
            return nil
        case 401, 403:
            if statusCode == 403 && httpMethod != "GET" {
                throw GatewayError.rejected(code: 403, message: errorDetail() ?? "The gateway turned the request away.")
            }
            if case .signedIn(let signedIn) = credential, let sentWith, !afterRenewing {
                do {
                    try await signedIn.renew(replacing: sentWith)
                } catch is CancellationError {
                    throw CancellationError()
                } catch GatewaySignIn.Failure.expired {
                    throw GatewayError.unauthorized(gatewayUsesSignIn: true)
                } catch GatewaySignIn.Failure.notPrivate {
                    throw GatewayError.rejected(code: 0, message: GatewayClient.notPrivate)
                } catch {
                    throw GatewayError.connectionLost("No session")
                }
                return try await sendHTTP(httpMethod, path, query: query, body: body, profile: profile, as: method, timeout: timeout, afterRenewing: true)
            }
            if case .signedIn = credential {
                throw GatewayError.rejected(code: 403, message: errorDetail() ?? "The gateway turned the request away.")
            }
            let probe = await probeStatusForAuth()
            try Task.checkCancellation()
            switch probe {
            case .reachable(let usesSignIn): throw GatewayError.unauthorized(gatewayUsesSignIn: usesSignIn)
            case .authRefused: throw GatewayError.unauthorized(gatewayUsesSignIn: false)
            case .unreachable: throw GatewayError.connectionLost("HTTP \(statusCode)")
            }
        case 400, 409, 422, 503:
            throw GatewayError.rejected(code: statusCode, message: errorDetail() ?? "HTTP \(statusCode)")
        default:
            throw GatewayError.connectionLost("HTTP \(statusCode)")
        }
    }

    /// A fresh, credential-free request to the exact Webapp address. The chat
    /// socket may predate a network change and is deliberately left alone.
    public func checkReachability() async -> GatewayReachability {
        await GatewayReachability.check(endpoint, expectedID: installID)
    }

    /// The Hermes version the gateway says it runs, from its open status page, which needs
    /// no sign-in. Nil when it does not say or cannot be asked.
    public func hermesVersion() async -> String? {
        var request = URLRequest(url: endpoint.url(path: "/api/status"))
        request.timeoutInterval = 5
        guard let (data, _) = try? await session.data(for: request),
              let status = try? JSONDecoder().decode(JSONValue.self, from: data),
              let version = status["version"]?.stringValue, !version.isEmpty
        else { return nil }
        return version
    }

    /// Whether a Hermes of this version keeps `/yolo` to the chat named. From 0.21.6 a
    /// session id it no longer holds is refused (`ba5bec3f2c9`); before, `config.set` took
    /// it for no chat at all and turned approvals off for its whole process. Its releases
    /// named by date all came before that; a version that cannot be read is taken as old.
    public static func keepsYoloToOneChat(version: String?) -> Bool {
        guard let version else { return false }
        let bare = version.drop { $0 == "v" }.prefix { $0 != "+" && $0 != "-" && !$0.isWhitespace }
        let parts = bare.split(separator: ".").map { Int($0) }
        guard parts.count >= 3, let major = parts[0], let minor = parts[1], let patch = parts[2], major < 2000 else { return false }
        return (major, minor, patch) >= (0, 21, 6)
    }

    private enum StatusAuthProbe {
        case reachable(usesSignIn: Bool)
        case authRefused
        case unreachable
    }

    private func probeStatusForAuth() async -> StatusAuthProbe {
        var request = URLRequest(url: endpoint.url(path: "/api/status"))
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse
        else { return .unreachable }
        if http.statusCode == 401 || http.statusCode == 403 { return .authRefused }
        guard let status = GatewayProbe.hermesStatus(data, response: response)
        else { return .unreachable }
        // Asking for sign-in is not the same as refusing tokens: a gateway lists
        // "session-token" among its ways in when a token is one of them, and then a
        // refusal means the token itself was wrong.
        if case .array(let ways)? = status["auth_providers"], ways.contains(.string("session-token")) {
            return .reachable(usesSignIn: false)
        }
        return .reachable(usesSignIn: status["auth_required"] == .bool(true))
    }

    private func gatewayUsesSignIn() async -> Bool {
        if case .reachable(let usesSignIn) = await probeStatusForAuth() { return usesSignIn }
        return false
    }
}

/// Refuses redirects, so a request carrying the token is never re-sent to another address.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

#if os(iOS)
extension GatewayClient {
    /// The share extension has its own device-only Keychain group. Never give it
    /// a password, the app's Keychain, or a refresh token it could rotate.
    public struct ShareAccess: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let installID: String?
        fileprivate let address: String
        fileprivate let secret: String
        fileprivate let user: String?
        fileprivate let provider: String?
        fileprivate let expiry: Date?
        public var description: String { "ShareAccess(hidden)" }
        public var debugDescription: String { description }

        public func sameAccount(as other: Self) -> Bool {
            guard installID == other.installID, installID?.isEmpty == false || address == other.address,
                  provider == other.provider, user == other.user else { return false }
            return user?.isEmpty == false || secret == other.secret
        }

        public func client() async throws -> GatewayClient {
            guard let endpoint = GatewayEndpoint(address),
                  await GatewayProbe.mayCarryToken(to: endpoint)
            else { throw GatewayError.notConnected }
            guard let user, let expiry else { return GatewayClient(endpoint: endpoint, token: secret) }
            guard expiry.timeIntervalSinceNow > 300 else { throw GatewayError.unauthorized(gatewayUsesSignIn: true) }
            let access = SignedIn(accessToken: secret, refreshToken: "", expiresAt: expiry, provider: "", userID: user)
            let session = SignedInSession(access, at: endpoint, mayUse: {
                await GatewayProbe.mayCarryToken(to: endpoint)
            })
            return GatewayClient(endpoint: endpoint, credential: .signedIn(session))
        }
    }

    public func shareAccess() async -> ShareAccess? {
        let url = endpoint.baseURL.absoluteString
        switch credential {
        case .tickets: return nil
        case .token(let token):
            return ShareAccess(installID: installID, address: url, secret: token,
                               user: nil, provider: nil, expiry: nil)
        case .signedIn(let session):
            let value = await session.latest
            return ShareAccess(installID: installID, address: url, secret: value.accessToken,
                               user: value.userID, provider: value.provider, expiry: value.expiresAt)
        }
    }
}
#endif
