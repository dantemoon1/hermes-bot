import Foundation
import Observation
import HermesKit
import Security

/// How this Mac hosts browser sessions for a remote Hermes gateway while awake.
public enum MacBrowserProfile: String, Codable, Equatable, Sendable, CaseIterable, Identifiable {
    /// Isolated persistent profile dedicated to bots (`~/Library/Application Support/Hermie/mac-browser/...`).
    case dedicated
    /// Explicit local opt-in snapshot of this Mac's default Chrome/Brave/Edge profile.
    case realProfile
    /// Never host browser sessions for remote bots on this Mac.
    case off

    public var id: String { rawValue }

    /// Wire mode string advertised to `plugin.hermie-device.mac_browser`.
    public var wireMode: String? {
        switch self {
        case .dedicated: "dedicated"
        case .realProfile: "real_profile"
        case .off: nil
        }
    }
}

/// Why `MacLink` notified the Mac browser host / relay of a lifecycle or policy transition.
public enum MacBrowserPolicyTrigger: Sendable, Equatable {
    /// Explicit policy change, sleep pause, Keychain failure, scope switch, or sign-out.
    case policyChanged
    /// Startup / reconnect reconciliation after loading saved state for the active gateway scope.
    case reconciled
    /// Transport-only reconnect on the same gateway; preserve surviving browser instances.
    case transportReset
}

/// Direct Hermes-to-Mac host connection scoped to one authenticated gateway installation.
/// On Mac, polls `mac_host` while remote access is enabled so any of the user's devices
/// (iPhone, iPad, Mac, even after locking the phone) can reach this Mac without QR pairing.
/// On iOS, queries `mac_host` status to display connected Macs in Settings.
@Observable @MainActor public final class MacLink {
    private struct Saved: Codable {
        var hostID: UUID = UUID()
        var remoteAccess: Bool = true
        var fullAccess: Bool = false
        var browserProfile: MacBrowserProfile = .dedicated

        init(
            hostID: UUID = UUID(),
            remoteAccess: Bool = true,
            fullAccess: Bool = false,
            browserProfile: MacBrowserProfile = .dedicated
        ) {
            self.hostID = hostID
            self.remoteAccess = remoteAccess
            self.fullAccess = fullAccess
            self.browserProfile = browserProfile
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hostID = try container.decodeIfPresent(UUID.self, forKey: .hostID) ?? UUID()
            remoteAccess = try container.decodeIfPresent(Bool.self, forKey: .remoteAccess) ?? true
            fullAccess = try container.decodeIfPresent(Bool.self, forKey: .fullAccess) ?? false
            browserProfile = try container.decodeIfPresent(MacBrowserProfile.self, forKey: .browserProfile) ?? .dedicated
        }
    }

    /// Start fail-closed until `prepare()` reads Keychain (or initializes the default on a fresh install).
    private var saved = Saved(remoteAccess: false, fullAccess: false, browserProfile: .off)
    @ObservationIgnored private let persist: (Data, String) throws -> Void
    @ObservationIgnored private let loadRecord: (String) throws -> Data?
    @ObservationIgnored private let removeRecord: (String) -> Void
    @ObservationIgnored private let isRevokedRecord: (String) -> Bool
    @ObservationIgnored private let setRevokedRecord: (Bool, String) -> Void
    @ObservationIgnored private var host: MacHostTransport?
    @ObservationIgnored private var lastKnownScope: String?
    @ObservationIgnored private var listenerOwner: UUID?
    @ObservationIgnored private var activeRemoteWork: Task<MacReply, Never>?
    private var generation = 0
    private var accessRevision = 0
    private var browserAccessRevision = 0

    public var revision: Int { generation }
    public var commandRevision: Int { accessRevision }
    public var browserRevision: Int { browserAccessRevision }
    public private(set) var available = false
    public private(set) var supportsBrowserRouting = false
    public private(set) var storageFailed = false
    public var snapshotCleanupError: String?
    public private(set) var onlineMacs: [MacHostInfo] = []
    public var hasScope: Bool { host != nil }
    public var scopeKey: String? { host?.scope }
    public var remoteAccess: Bool { saved.remoteAccess }
    public var fullAccess: Bool { saved.fullAccess }
    public var browserProfile: MacBrowserProfile { saved.browserProfile }
    public var hasOnlineMac: Bool { !onlineMacs.isEmpty }
    public var hostID: String { saved.hostID.uuidString.uppercased() }

    public typealias Handler = @MainActor (MacLookup) async -> MacReply
    @ObservationIgnored public var local: Handler?
    /// Invoked immediately on Mac whenever remote access, browser profile, pause, or scope reset changes.
    @ObservationIgnored public var onBrowserPolicyChange: (@MainActor (_ scope: String?, _ remoteAccess: Bool, _ profile: MacBrowserProfile, _ trigger: MacBrowserPolicyTrigger) -> Void)?

    init() {
        persist = LocalRecord.write
        loadRecord = LocalRecord.read
        removeRecord = LocalRecord.remove
        isRevokedRecord = LocalRecord.isRevoked
        setRevokedRecord = LocalRecord.setRevoked
    }

    init(
        transport: MacHostTransport,
        remoteAccess: Bool = true,
        load: @escaping (String) throws -> Data? = { _ in nil },
        remove: @escaping (String) -> Void = { _ in },
        isRevoked: @escaping (String) -> Bool = { _ in false },
        setRevoked: @escaping (Bool, String) -> Void = { _, _ in },
        persist: @escaping (Data, String) throws -> Void
    ) {
        self.persist = persist
        self.loadRecord = load
        self.removeRecord = remove
        self.isRevokedRecord = isRevoked
        self.setRevokedRecord = setRevoked
        self.host = transport
        self.lastKnownScope = transport.scope
        self.saved = Saved(remoteAccess: remoteAccess, fullAccess: false)
    }

    public func prepare(_ roster: RosterModel) async {
        let start = generation
        guard let transport = await MacHostTransport.gateway(roster), !Task.isCancelled, start == generation else { return }
        if let priorScope = host?.scope ?? lastKnownScope, priorScope != transport.scope {
            reset(forget: false, preserveBrowser: false)
        }
        let settledGeneration = generation
        if host == nil || storageFailed {
            host = transport
            lastKnownScope = transport.scope
            #if os(macOS)
            loadSavedState(for: transport.scope)
            #endif
        }
        let browserSupported = await roster.webClient?.supportsMacBrowserPlugin() ?? false
        if generation == settledGeneration {
            supportsBrowserRouting = browserSupported
        }
        await refreshStatus()
        #if os(macOS)
        onBrowserPolicyChange?(transport.scope, saved.remoteAccess, saved.browserProfile, .reconciled)
        #endif
    }

    #if os(macOS)
    func loadSavedState(for scope: String) {
        do {
            storageFailed = false
            if let data = try loadRecord(scope) {
                saved = try JSONDecoder().decode(Saved.self, from: data)
                if isRevokedRecord(scope) {
                    saved.remoteAccess = false
                    saved.fullAccess = false
                    saved.browserProfile = .off
                }
            } else if isRevokedRecord(scope) {
                // A previous revocation failed Keychain persistence; stay disabled even after Keychain recovers.
                saved = Saved(hostID: saved.hostID, remoteAccess: false, fullAccess: false, browserProfile: .off)
            } else {
                // Brand-new installation with no saved preference defaults remoteAccess ON, fullAccess OFF,
                // and isolated dedicated browser hosting ON (real-profile personal cookies remain opt-in).
                let fresh = Saved(remoteAccess: true, fullAccess: false, browserProfile: .dedicated)
                if !save(fresh) {
                    saved = Saved(hostID: fresh.hostID, remoteAccess: false, fullAccess: false, browserProfile: .off)
                }
            }
        } catch {
            // Fail closed if the saved preference cannot be read from Keychain.
            storageFailed = true
            saved = Saved(hostID: saved.hostID, remoteAccess: false, fullAccess: false, browserProfile: .off)
        }
    }
    #endif

    public func refreshStatus() async {
        guard let host else { return }
        let start = generation
        do {
            let macs = try await host.status()
            if generation == start {
                available = true
                onlineMacs = macs
            }
        } catch {
            if generation == start {
                available = false
                onlineMacs = []
            }
        }
    }

    #if os(macOS)
    public func setRemoteAccess(_ enabled: Bool) {
        guard enabled != remoteAccess else { return }
        var next = saved
        next.remoteAccess = enabled
        accessRevision += 1
        browserAccessRevision += 1
        if !enabled {
            activeRemoteWork?.cancel()
            activeRemoteWork = nil
        }
        _ = save(next)
        if !remoteAccess, let host {
            let id = saved.hostID.uuidString.uppercased()
            Task { try? await host.offline(hostID: id) }
        }
        onBrowserPolicyChange?(host?.scope, saved.remoteAccess, saved.browserProfile, .policyChanged)
    }

    public func setFullAccess(_ enabled: Bool) {
        guard enabled != fullAccess else { return }
        var next = saved
        next.fullAccess = enabled
        accessRevision += 1
        _ = save(next)
    }

    public func setBrowserProfile(_ profile: MacBrowserProfile) {
        guard profile != browserProfile else { return }
        var next = saved
        next.browserProfile = profile
        browserAccessRevision += 1
        _ = save(next)
        onBrowserPolicyChange?(host?.scope, saved.remoteAccess, saved.browserProfile, .policyChanged)
    }
    #endif

    /// Local Mac tool handler for turns submitted directly from this Mac.
    /// Safe reads on this Mac remain available independent of "Allow from other devices" (`remoteAccess`);
    /// commands, writes, and direct file paths require `fullAccess`.
    /// Remote devices (iPhone/iPad) return `nil` here because Hermes routes `hermie_mac`
    /// straight to the connected Mac through `mac_host`.
    func tool(bot: String, client: GatewayClient, current: @escaping @MainActor @Sendable () -> Bool) -> MacTool? {
        guard let local else { return nil }
        let start = generation, access = accessRevision
        return MacTool { [weak self, weak client] toolRequest in
            guard let self, let request = MacLookup(request: toolRequest, bot: bot),
                  generation == start, current(), !Task.isCancelled else { return nil }
            guard let client, let scope = host?.scope, await client.usesSessionAuthority,
                  await client.macAccessKey() == scope, generation == start, current(),
                  !Task.isCancelled else { return nil }
            if request.requiresFullAccess && (!fullAccess || accessRevision != access) {
                return "Full access is off on this Mac. Turn on Full access in Hermie → Settings → Devices to run commands, edit files, or access direct paths."
            }
            let result = await local(request)
            guard await client.macAccessKey() == scope else { return nil }
            if request.requiresFullAccess && (!fullAccess || accessRevision != access) { return nil }
            guard current(), generation == start, !Task.isCancelled else { return nil }
            switch result {
            case .toolOutput(let text):
                Telemetry.shared.record(.macDeviceRead(outcome: .ok))
                return text
            case .unshared:
                Telemetry.shared.record(.macDeviceRead(outcome: .denied))
                return request.requiresFullAccess
                    ? "Full access is off on this Mac. Turn on Full access in Hermie → Settings → Devices to run commands, edit files, or access direct paths."
                    : nil
            case .unreadable:
                Telemetry.shared.record(.macDeviceRead(outcome: .error))
                return request.command != nil ? "The command did not finish on your Mac." : nil
            }
        }
    }

    private func save(_ next: Saved) -> Bool {
        guard let host else { return false }
        do {
            try persist(JSONEncoder().encode(next), host.scope)
            setRevokedRecord(false, host.scope)
            saved = next
            storageFailed = false
            return true
        } catch {
            // Fail closed on write failure and persist a non-Keychain revocation marker so
            // remote access cannot silently re-enable later if Keychain recovers with no record.
            removeRecord(host.scope)
            setRevokedRecord(true, host.scope)
            activeRemoteWork?.cancel()
            activeRemoteWork = nil
            saved = Saved(hostID: saved.hostID, remoteAccess: false, fullAccess: false, browserProfile: .off)
            accessRevision += 1
            browserAccessRevision += 1
            storageFailed = true
            #if os(macOS)
            let id = saved.hostID.uuidString.uppercased()
            Task { try? await host.offline(hostID: id) }
            onBrowserPolicyChange?(host.scope, false, .off, .policyChanged)
            #endif
            return false
        }
    }

    /// Pauses active work (e.g. on Mac sleep) without permanently terminating the outer `listen` loop,
    /// so waking resumes polling cleanly without requiring a new GatewayClient.
    public func pause() {
        generation += 1
        activeRemoteWork?.cancel()
        activeRemoteWork = nil
        #if os(macOS)
        if let host {
            let id = saved.hostID.uuidString.uppercased()
            Task { try? await host.offline(hostID: id) }
            onBrowserPolicyChange?(host.scope, false, saved.browserProfile, .policyChanged)
        }
        #endif
    }

    func reset(forget: Bool = false, preserveBrowser: Bool = false) {
        let previousHost = host
        let previousScope = previousHost?.scope ?? lastKnownScope
        let previousID = saved.hostID.uuidString.uppercased()
        listenerOwner = nil
        activeRemoteWork?.cancel()
        activeRemoteWork = nil
        generation += 1
        browserAccessRevision += 1
        if forget, let scope = previousScope {
            removeRecord(scope)
            setRevokedRecord(false, scope)
        }
        #if os(macOS)
        if let previousHost {
            Task { try? await previousHost.offline(hostID: previousID) }
        }
        if preserveBrowser {
            if let previousHost {
                onBrowserPolicyChange?(previousHost.scope, saved.remoteAccess, saved.browserProfile, .transportReset)
            }
        } else if let scope = previousScope {
            lastKnownScope = nil
            onBrowserPolicyChange?(scope, false, forget ? .off : saved.browserProfile, .policyChanged)
        }
        #endif
        if preserveBrowser {
            lastKnownScope = previousScope
        } else {
            lastKnownScope = nil
        }
        host = nil
        available = false
        supportsBrowserRouting = false
        storageFailed = false
        snapshotCleanupError = nil
        onlineMacs = []
        saved = Saved(remoteAccess: false, fullAccess: false, browserProfile: .off)
    }

    #if os(macOS)
    /// Polls `mac_host` while this Mac is awake and remote access is enabled,
    /// handling incoming `hermie_mac` tool requests directly from the Hermes gateway.
    public func listen(
        name: String,
        unlocked: @escaping @MainActor () -> Bool,
        heartbeatInterval: Duration = .seconds(3),
        read: @escaping Handler
    ) async {
        guard let host else { return }
        let owner = UUID()
        listenerOwner = owner
        let scope = host.scope
        let hostName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Mac" : name
        var announcedOffline = false
        var backoff = 1
        defer {
            // Only send offline if this listener is still the active owner (avoid racing a newer listener).
            if listenerOwner == owner {
                listenerOwner = nil
                let id = saved.hostID.uuidString.uppercased()
                Task { try? await host.offline(hostID: id) }
            }
        }

        while !Task.isCancelled, listenerOwner == owner, self.host?.scope == scope {
            let active = unlocked() && remoteAccess
            if !active {
                if !announcedOffline {
                    announcedOffline = true
                    try? await host.offline(hostID: saved.hostID.uuidString.uppercased())
                }
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            announcedOffline = false
            let id = saved.hostID.uuidString.uppercased()
            do {
                if let query = try await host.poll(hostID: id, name: hostName, fullAccess: fullAccess) {
                    available = true
                    backoff = 1
                    guard let callID = query.call else { continue }
                    let reply: MacReply
                    if !unlocked() || !remoteAccess || (query.requiresFullAccess && !fullAccess) {
                        reply = .unshared
                    } else {
                        let started = await executeWithHeartbeat(
                            host: host,
                            hostID: id,
                            callID: callID,
                            interval: heartbeatInterval,
                            query: query,
                            read: read
                        )
                        // Re-verify remote access and Full access after execution so revoking
                        // access mid-flight never leaks the finished result.
                        if !unlocked() || !remoteAccess || (query.requiresFullAccess && !fullAccess) {
                            reply = .unshared
                        } else {
                            reply = started
                        }
                    }
                    switch reply {
                    case .toolOutput(let text):
                        Telemetry.shared.record(.macDeviceRead(outcome: .ok))
                        try? await host.reply(hostID: id, callID: callID, answer: text, unshared: false)
                    case .unshared:
                        Telemetry.shared.record(.macDeviceRead(outcome: .denied))
                        try? await host.reply(hostID: id, callID: callID, answer: "", unshared: true)
                    case .unreadable:
                        Telemetry.shared.record(.macDeviceRead(outcome: .error))
                        let message = query.command != nil
                            ? "The command did not finish on your Mac."
                            : "Couldn’t read that source on your Mac."
                        try? await host.reply(hostID: id, callID: callID, answer: message, unshared: false)
                    }
                    // Immediately check for another queued tool call in the same turn.
                    continue
                }
                available = true
                backoff = 1
                try? await Task.sleep(for: .seconds(1))
            } catch {
                if Task.isCancelled || listenerOwner != owner { break }
                available = false
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(15, backoff * 2)
            }
        }
    }

    private func executeWithHeartbeat(
        host: MacHostTransport,
        hostID: String,
        callID: UUID,
        interval: Duration,
        query: MacLookup,
        read: @escaping Handler
    ) async -> MacReply {
        let work = Task { @MainActor in
            await read(query)
        }
        activeRemoteWork = work
        let heart = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                if !remoteAccess {
                    work.cancel()
                    return
                }
                if let cancelled = try? await host.heartbeat(hostID: hostID, callID: callID), cancelled {
                    work.cancel()
                    return
                }
            }
        }
        defer {
            heart.cancel()
            if activeRemoteWork == work { activeRemoteWork = nil }
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
            heart.cancel()
        }
    }
    #endif
}

/// An opaque local pointer allows revocation even if Keychain deletion fails.
@MainActor private enum LocalRecord {
    private static let store = UserDefaults.standard
    private static func name(_ scope: String) -> String { "Hermie.MacLink.v1." + scope }
    private static func revokedKey(_ scope: String) -> String { "Hermie.MacLink.revoked." + scope }
    static func isRevoked(_ scope: String) -> Bool { store.bool(forKey: revokedKey(scope)) }
    static func setRevoked(_ revoked: Bool, _ scope: String) {
        if revoked { store.set(true, forKey: revokedKey(scope)) }
        else { store.removeObject(forKey: revokedKey(scope)) }
    }
    private static func keyQuery(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.dantemoon1.hermes-bot.mac-link",
         kSecAttrAccount as String: id, kSecAttrSynchronizable as String: false, kSecUseDataProtectionKeychain as String: true]
    }

    static func read(_ scope: String) throws -> Data? {
        guard let id = store.string(forKey: name(scope)) else { return nil }
        var item: CFTypeRef?
        var lookup = keyQuery(id)
        lookup[kSecReturnData as String] = true
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw MacHostTransport.Unavailable() }
        return data
    }

    static func write(_ data: Data, _ scope: String) throws {
        let old = store.string(forKey: name(scope))
        let id = UUID().uuidString
        var record = keyQuery(id)
        record[kSecValueData as String] = data
        record[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(record as CFDictionary, nil) == errSecSuccess else { throw MacHostTransport.Unavailable() }
        store.set(id, forKey: name(scope))
        if let old { SecItemDelete(keyQuery(old) as CFDictionary) }
    }

    static func remove(_ scope: String) {
        if let id = store.string(forKey: name(scope)) {
            store.removeObject(forKey: name(scope))
            SecItemDelete(keyQuery(id) as CFDictionary)
        }
    }
}
