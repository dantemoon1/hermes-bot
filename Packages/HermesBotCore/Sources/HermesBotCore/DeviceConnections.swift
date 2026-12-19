import Foundation
import HermesKit
import Observation

/// The platform's permission and the person's choice to use a source with this
/// account are independent. All bots on that account see the same choices.
@MainActor @Observable
public final class DeviceConnections {
    public enum Source: String, CaseIterable, Sendable {
        case calendar, reminders, contacts
    }

    public enum Permission: Sendable { case unknown, allowed, denied, restricted, limited }
    public enum Access: String, Sendable { case available, connected, denied, unavailable, off }

    public typealias PhoneToolHandler = @MainActor @Sendable (PhoneToolRequest, @escaping @MainActor @Sendable () -> Bool) async -> String?
    public typealias PhoneBrowserHandler = @MainActor @Sendable (PhoneBrowserRequest, @escaping @MainActor @Sendable () -> Bool) async -> String?

    private var permissions: [Source: Permission] = [:]
    var choices: [Source: Bool] = [:]
    /// Explicit user toggles made while a transient plugin probe is still pending; reconciled once settled.
    var pendingChoices: [Source: Bool] = [:]
    private var revisions: [Source: Int] = [:]
    public var companion: (any DeviceCompanion)?
    /// Live native iPhone/iPad handler for the `hermie_phone` tool. When both this handler and
    /// `gatewaySupportsPhoneTool` are active, ordinary chat messages go straight to the bot.
    @ObservationIgnored public var phoneToolHandler: PhoneToolHandler?
    /// Live native iPhone/iPad handler for the `hermie_phone_browser` WKWebView tool (`0.14.0+`).
    @ObservationIgnored public var phoneBrowserHandler: PhoneBrowserHandler?
    /// Invoked immediately when phone browsing is turned off, the app backgrounds, or the scope deactivates.
    /// Passes `(scopeKey, closeLiveViews)` — `closeLiveViews` is true on disable/scope-switch/sign-out and
    /// false on temporary backgrounding so a user's open tab state can still be inspected if they return.
    @ObservationIgnored public var onPhoneBrowserDisabled: (@MainActor (_ scopeKey: String, _ closeLiveViews: Bool) -> Void)?
    /// True when the connected gateway plugin advertises `hermie_phone` (`0.10.0+`).
    /// Keeps older `0.9.1` gateways working with plain `hermie-mac-v1:` and local fallback.
    public internal(set) var gatewaySupportsPhoneTool = false
    /// True when the connected gateway plugin advertises `phone_browser` (`0.14.0+`).
    public internal(set) var gatewaySupportsPhoneBrowser = false
    /// User opt-in for "Use This iPhone While Open" (default OFF, scoped per gateway install).
    public internal(set) var phoneBrowserEnabled = false
    var pendingPhoneBrowserEnabled: Bool?
    public struct PendingBrowserWipe: Codable, Sendable, Equatable {
        public let scopeKey: String
        public let profiles: [String]

        public init(scopeKey: String, profiles: [String]) {
            self.scopeKey = scopeKey
            self.profiles = profiles
        }
    }

    /// Bot profiles that have created a persistent `WKWebsiteDataStore` under this gateway scope.
    public internal(set) var phoneBrowserProfiles: Set<String> = []
    /// Retired `scopeKey`s awaiting disk cleanup (their active `scopeKey` was already rotated to a
    /// brand-new empty store so old cookies can never be reopened even after a crash/force-quit).
    public internal(set) var pendingBrowserWipes: [PendingBrowserWipe] = []
    public var phoneToolEnabled: Bool { phoneToolHandler != nil && gatewaySupportsPhoneTool }
    public var canAttachPhoneBrowser: Bool {
        live && !isSample && active && phoneBrowserEnabled && gatewaySupportsPhoneBrowser && phoneBrowserHandler != nil
    }
    /// Persist only the namespace, never the source values. Removing the
    /// account file also retires the old on-device choices on re-pairing.
    public internal(set) var scopeKey = UUID().uuidString
    public var active = true {
        didSet {
            if !active && oldValue {
                generation += 1
                companion?.cancelAll()
                onPhoneBrowserDisabled?(scopeKey, false)
            }
        }
    }
    private(set) var generation = 0
    public var finishedSetup = false { didSet { if finishedSetup { _ = persist() } } }
    public internal(set) var store: DeviceSourceStore?
    public internal(set) var destination: String?
    public internal(set) var policy: JSONValue?
    /// True when the initial `plugin.hermie-device` capabilities/describe probe hit a transient
    /// network or timeout failure and should be retried on reconnect instead of staying off all session.
    public internal(set) var pluginPending = false
    public var isSample: Bool { store == nil }
    public func limited(_ source: Source) -> Bool { permissions[source] == .limited }
    public internal(set) var requesting: Source?
    var file: URL?
    var gatewayInstallID: String?
    var gatewayAccount: String?
    var writes: [String: DeviceWrite] = [:]
    var live = true

    func deactivate() {
        live = false
        active = false
        onPhoneBrowserDisabled?(scopeKey, true)
    }

    public func setPhoneBrowserEnabled(_ enabled: Bool) {
        guard live, !isSample, phoneBrowserEnabled != enabled else { return }
        phoneBrowserEnabled = enabled
        if pluginPending { pendingPhoneBrowserEnabled = enabled }
        if !enabled {
            persistRevocation()
            onPhoneBrowserDisabled?(scopeKey, true)
        } else {
            _ = persist()
        }
    }

    public func recordPhoneBrowserProfile(_ profile: String) {
        let trimmed = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard live, !isSample, !trimmed.isEmpty else { return }
        if phoneBrowserProfiles.insert(trimmed).inserted {
            _ = persist()
        }
    }

    public func clearPhoneBrowserProfiles(keeping failed: Set<String> = []) {
        guard live, !isSample else { return }
        if phoneBrowserProfiles != failed {
            phoneBrowserProfiles = failed
            _ = persist()
        }
    }

    /// Immediately retires the current `scopeKey` and mints a fresh empty `scopeKey` on disk,
    /// closing live tabs for the old scope so subsequent browsing can NEVER see old cookies even
    /// if WebKit cleanup hangs or the app is force-quit mid-wipe.
    @discardableResult
    public func rotatePhoneBrowserScope() -> (oldScopeKey: String, oldProfiles: [String]) {
        let oldScope = scopeKey
        let oldProfiles = Array(phoneBrowserProfiles).sorted()
        guard live, !isSample else { return (oldScope, oldProfiles) }
        scopeKey = UUID().uuidString
        phoneBrowserProfiles.removeAll()
        if !pendingBrowserWipes.contains(where: { $0.scopeKey == oldScope }) {
            pendingBrowserWipes.append(PendingBrowserWipe(scopeKey: oldScope, profiles: oldProfiles))
        }
        if !persist() {
            // Fail closed: if the rotated scope cannot be saved, remove the old access file
            // so the retired scopeKey and its cookies can never be restored on next launch.
            persistRevocation()
        }
        onPhoneBrowserDisabled?(oldScope, true)
        return (oldScope, oldProfiles)
    }

    /// Records the outcome of cleaning up a retired `scopeKey` from disk.
    public func finishPendingBrowserWipe(scopeKey retiredScope: String, remainingProfiles: Set<String>) {
        guard live, !isSample else { return }
        if remainingProfiles.isEmpty {
            pendingBrowserWipes.removeAll { $0.scopeKey == retiredScope }
        } else {
            let sorted = Array(remainingProfiles).sorted()
            if let idx = pendingBrowserWipes.firstIndex(where: { $0.scopeKey == retiredScope }) {
                pendingBrowserWipes[idx] = PendingBrowserWipe(scopeKey: retiredScope, profiles: sorted)
            } else {
                pendingBrowserWipes.append(PendingBrowserWipe(scopeKey: retiredScope, profiles: sorted))
            }
        }
        _ = persist()
    }
    public func disconnect(_ source: Source) {
        choose(source, enabled: false)
        persistRevocation()
    }

    public func access(_ source: Source) -> Access {
        switch permissions[source] ?? .unknown {
        case .denied: .denied
        case .restricted: .unavailable
        case .unknown: .available
        case .limited, .allowed: choices[source] == true ? .connected : choices[source] == false ? .off : .available
        }
    }

    /// An OS grant alone never selects a destination. Losing a grant also
    /// invalidates work already prepared under it, even if later restored.
    func update(_ source: Source, permission: Permission) {
        guard permissions[source] != permission else { return }
        permissions[source] = permission
        if permission != .allowed && permission != .limited {
            choices[source] = nil
            pendingChoices[source] = nil
        }
        revisions[source, default: 0] += 1
    }

    func choose(_ source: Source, enabled: Bool) {
        guard permissions[source] == .allowed || permissions[source] == .limited, choices[source] != enabled else { return }
        choices[source] = enabled
        if pluginPending { pendingChoices[source] = enabled }
        revisions[source, default: 0] += 1
    }

    public func revision(_ source: Source) -> Int { revisions[source, default: 0] }

    func tool(id: String = UUID().uuidString, client: GatewayClient, current: @escaping @MainActor @Sendable () -> Bool) -> PhoneTool? {
        guard live, !isSample, gatewaySupportsPhoneTool, let handler = phoneToolHandler else { return nil }
        let expectedKey = file?.lastPathComponent
        return PhoneTool(id: id) { [weak self, weak client] request in
            guard let self, let client, live, !isSample, current(), !Task.isCancelled else { return nil }
            guard await client.usesSessionAuthority,
                  let identity = await client.deviceIdentity(), identity.trusted else { return nil }
            if let expectedKey, identity.key != expectedKey { return nil }
            let stillValid: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return live && !isSample && current() && !Task.isCancelled
            }
            let answer = await handler(request, stillValid)
            guard stillValid(),
                  let after = await client.deviceIdentity(), after.trusted,
                  expectedKey == nil || after.key == expectedKey else { return nil }
            return answer
        }
    }

    func phoneBrowserTool(id: String = UUID().uuidString, client: GatewayClient, current: @escaping @MainActor @Sendable () -> Bool) -> PhoneBrowserTool? {
        guard canAttachPhoneBrowser, let handler = phoneBrowserHandler else { return nil }
        let expectedKey = file?.lastPathComponent
        let preExecutionRefusal = #"{"ok":false,"error":"phone_backgrounded","fallback":"server","dispatched":false,"message":"Hermie is not open in the foreground or phone browsing is off."}"#
        return PhoneBrowserTool(id: id) { [weak self, weak client] request in
            guard let self, let client, live, !isSample, active, phoneBrowserEnabled,
                  current(), !Task.isCancelled else {
                return preExecutionRefusal
            }
            guard await client.usesSessionAuthority,
                  let identity = await client.deviceIdentity(), identity.trusted else {
                return preExecutionRefusal
            }
            if let expectedKey, identity.key != expectedKey { return preExecutionRefusal }
            let expectedScope = scopeKey
            let stillValid: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return live && !isSample && active && phoneBrowserEnabled && scopeKey == expectedScope
                    && current() && !Task.isCancelled
            }
            let answer = await handler(request, stillValid)
            // Preserve confirmed pre-execution refusals (`dispatched: false` + `fallback: "server"`)
            // even if the app backgrounded while queued so the gateway can safely fall back to server.
            if let answer, Self.isConfirmedPreExecutionFallback(answer) {
                return answer
            }
            guard stillValid(),
                  let after = await client.deviceIdentity(), after.trusted,
                  expectedKey == nil || after.key == expectedKey else { return nil }
            return answer
        }
    }

    private static func isConfirmedPreExecutionFallback(_ raw: String) -> Bool {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (obj["ok"] as? Bool) == false
            && (obj["dispatched"] as? Bool) == false
            && (obj["fallback"] as? String) == "server"
    }

    // The 6A simulator fixture keeps fictional grants and reminders in memory.
    #if DEBUG
    public func simulate(_ source: Source, allow: Bool) {
        update(source, permission: allow ? .allowed : .denied)
        if allow { choose(source, enabled: true) }
    }

    public func resetSample() {
        generation += 1
        permissions.removeAll()
        choices.removeAll()
        reminders.removeAll()
    }

    public struct Reminder: Equatable, Sendable {
        public let id: UUID
        public let title: String
        public private(set) var removed = false
        fileprivate mutating func remove() { removed = true }
    }

    private(set) var reminders: [String: [Int: Reminder]] = [:]

    public func reminder(in session: String, row: Int) -> Reminder? { reminders[session]?[row] }

    public func undo(_ item: Reminder, in session: String, row: Int) {
        guard active, access(.reminders) == .connected, reminders[session]?[row] == item, !item.removed else { return }
        reminders[session]?[row]?.remove()
    }

    func add(_ title: String, id: UUID, in session: String, row: Int) -> Bool {
        guard active, access(.reminders) == .connected, reminders[session]?[row] == nil else { return false }
        reminders[session, default: [:]][row] = Reminder(id: id, title: title)
        return true
    }
    #endif
}

#if DEBUG
extension RosterModel {
    /// Only the local pretend gateway can opt into this experiment. No discovery
    /// RPC on ordinary connections, including other simulator fixtures.
    public func startSampleConnections() async {
        guard deviceConnections == nil, gatewayIsFixed, gatewayAddress?.hasPrefix("127.0.0.1:") == true,
              let client = try? await liveClient() else { return }
        let load = loadCount
        guard let result = try? await client.request("hermie.device.describe", timeout: .seconds(3)),
              result == DeviceTurn.audience, load == loadCount,
              connectionID == ObjectIdentifier(client), deviceConnections == nil else { return }
        deviceConnections = DeviceConnections()
    }
}

/// A single use of a single device, directed to the socket that submitted the
/// turn. These three deterministic requests exercise the protocol with invented
/// data. No general tool invocation or real source is available here.
@MainActor @Observable
public final class DeviceTurn {
    typealias Source = DeviceConnections.Source
    static let audience: JSONValue = .object([
        "version": .number(1), "server": .string("sample"), "account": .string("alex"),
        "provider": .string("northwind"), "revision": .number(1)
    ])

    enum Action: Equatable {
        case freeTime, email, groceries(String)

        // Fixture grammar only. In particular the gateway cannot decide that a
        // suggestion, quoted text or attachment is an instruction to write.
        init?(_ text: String) {
            let words = text.trimmingCharacters(in: CharacterSet(charactersIn: ".?!"))
            let lower = words.lowercased()
            switch lower {
            case "can i fit in a run before dinner", "when am i free", "check my calendar", "check again":
                self = .freeTime
            case "what is sam's email", "what’s sam’s email", "what's sam's email", "find sam":
                self = .email
            default:
                let suffix = " to groceries"
                guard lower.hasPrefix("add "), lower.hasSuffix(suffix) else { return nil }
                let item = words.dropFirst(4).dropLast(suffix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !item.isEmpty, item.count <= 60, !item.contains("\n") else { return nil }
                self = .groceries(item)
            }
        }

        var source: Source {
            switch self {
            case .freeTime: .calendar
            case .email: .contacts
            case .groceries: .reminders
            }
        }
    }

    public let id = UUID()
    public var source: DeviceConnections.Source { action.source }
    public private(set) var waiting = false
    let connections: DeviceConnections
    let action: Action
    private let session: String
    private let profile: String
    private let revision: Int
    private let valid: () -> Bool
    private let expires = ContinuousClock.now + .seconds(90)
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var answer: ((JSONValue) -> Void)?

    init?(_ words: String, bot: Bot, chat: ChatModel, roster: RosterModel) {
        guard let connections = roster.deviceConnections, connections.active,
              let action = Action(words), let session = bot.chat?.liveID, bot.provider == "northwind" else { return nil }
        self.connections = connections
        self.action = action
        self.session = session
        profile = bot.id
        revision = connections.revision(action.source)
        let load = roster.loadCount, generation = connections.generation, leaves = chat.leaves
        let connection = roster.connectionID
        valid = { [weak chat, weak roster, weak connections] in
            guard let roster, let chat, let connections, connections.active, connections.generation == generation,
                  chat.leaves == leaves, chat.belongs(to: ChatTarget(bot), in: roster),
                  roster.deviceConnections === connections, roster.loadCount == load,
                  roster.connectionID == connection, roster.phase == .loaded, roster.connectionIssue == nil,
                  let current = roster.bots.first(where: { $0.id == bot.id }) else { return false }
            return current.chat?.liveID == session && current.provider == bot.provider && current.model == bot.model
        }
    }

    var offer: JSONValue? {
        guard authorizedToProceed else { return nil }
        return .object(["id": .string(id.uuidString), "audience": Self.audience,
                        "sources": .object(Dictionary(uniqueKeysWithValues: Source.allCases.map {
                            ($0.rawValue, JSONValue.string(connections.access($0).rawValue))
                        }))])
    }

    func listen(_ events: AsyncStream<GatewayEvent>, on client: GatewayClient, in open: LiveChat) {
        guard listener == nil, open.storedID == session || open.storedID == nil else { return }
        listener = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                guard event.type == "hermie.device.request", event.sessionID == open.sessionID,
                      event.payload["id"] == .string(id.uuidString) else { continue }
                receive(event.payload, on: client, liveID: open.sessionID)
                return
            }
        }
    }

    private func receive(_ request: JSONValue, on client: GatewayClient, liveID: String) {
        let id = id.uuidString
        answer = { result in
            // A lost acknowledgement never causes another execution or send.
            Task {
                _ = try? await client.request("hermie.device.result", .object([
                    "id": .string(id), "session_id": .string(liveID), "audience": Self.audience, "result": result
                ]), timeout: .seconds(5))
            }
        }
        guard request["audience"] == Self.audience, request["profile"] == .string(profile),
              request["source"] == .string(source.rawValue), let number = request["row"]?.numberValue,
              let row = Int(exactly: number), row > 0 else { return cancel() }
        self.row = row
        guard authorizedToProceed else { return cancel() }
        switch connections.access(source) {
        case .connected: finish()
        case .available:
            waiting = true
            deadline = Task { [weak self, expires] in
                do { try await Task.sleep(until: expires, clock: .continuous) } catch { return }
                self?.cancel()
            }
        case .denied, .off, .unavailable: cancel()
        }
    }

    private var row = 0
    private var closed = false
    private var authorizedToProceed: Bool {
        !closed && valid() && ContinuousClock.now < expires && connections.revision(source) == revision
    }

    public func decide(allow: Bool) {
        guard waiting, authorizedToProceed else { return cancel() }
        connections.simulate(source, allow: allow)
        if allow { finish() } else { cancel() }
    }

    private func finish() {
        guard valid(), ContinuousClock.now < expires, connections.access(source) == .connected, answer != nil else { return cancel() }
        switch action {
        case .freeTime: settle(.string("17:00–18:00 America/Chicago"))
        case .email: settle(.string("sam@example.invalid"))
        case .groceries(let title): settle(.bool(connections.add(title, id: id, in: session, row: row)))
        }
    }

    private func settle(_ result: JSONValue) {
        closed = true
        waiting = false
        deadline?.cancel()
        let send = answer
        answer = nil
        send?(result)
    }

    public func cancel() {
        // When the user leaves during submit, keep listening just long enough
        // to decline a matching request. The turn's owner closes the stream.
        settle(.null)
    }

    func end() {
        listener?.cancel()
        cancel()
    }
}
#endif
