import Foundation
import HermesKit

/// Only identifiers and the store's opaque undo key. Never save query
/// results, contacts, reminder titles, calendar names or prompt text.
struct DeviceWrite: Codable {
    var token: String?
    var removed = false
    var created = Date()
}

extension DeviceConnections {
    private struct Saved: Codable {
        var scope: String?
        var route: String?
        var choices: [String: Bool]
        var finished: Bool
        var writes: [String: DeviceWrite]
        var phoneBrowserEnabled: Bool?
        var phoneBrowserProfiles: [String]?
        var pendingBrowserWipe: Bool?
        var pendingBrowserWipes: [PendingBrowserWipe]?
        var installID: String?
        var account: String?
    }

    struct PersistedBrowserRecord: Sendable {
        let scopeKey: String
        let profiles: [String]
        let pendingWipes: [PendingBrowserWipe]
        let installID: String?
        let account: String?
    }

    static func readPersistedBrowserRecord(from file: URL) -> PersistedBrowserRecord? {
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              let scope = saved.scope, UUID(uuidString: scope) != nil else { return nil }
        return PersistedBrowserRecord(
            scopeKey: scope,
            profiles: saved.phoneBrowserProfiles ?? [],
            pendingWipes: saved.pendingBrowserWipes ?? [],
            installID: saved.installID,
            account: saved.account
        )
    }

    /// Rewrites a departing gateway's `DeviceAccess` file so ONLY the un-cleared
    /// `(scopeKey, failedProfiles)` marker remains — stripping all device grants (`choices`),
    /// `writes`, `route`, and `finished` AND flagging `pendingBrowserWipe = true` so if the app
    /// exits before WebKit finishes deletion, reconnecting will ALWAYS mint a brand-new `scopeKey`
    /// and never reopen the old store's cookies. If the rewrite fails, removes the file outright.
    static func stripToPendingBrowserWipe(
        file: URL,
        scopeKey: String,
        failedProfiles: Set<String>,
        pendingWipes: [PendingBrowserWipe] = [],
        installID: String?,
        account: String?
    ) {
        let stripped = Saved(
            scope: scopeKey,
            route: nil,
            choices: [:],
            finished: false,
            writes: [:],
            phoneBrowserEnabled: false,
            phoneBrowserProfiles: failedProfiles.isEmpty ? nil : Array(failedProfiles).sorted(),
            pendingBrowserWipe: true,
            pendingBrowserWipes: pendingWipes.isEmpty ? nil : pendingWipes,
            installID: installID,
            account: account
        )
        do {
            try JSONEncoder().encode(stripped).write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func restore(preservePending: Bool = false) {
        guard let file, let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        // If a previous sign-out wipe was interrupted before WebKit deleted the old store,
        // NEVER reuse the retired `saved.scope` — mint a fresh empty `scopeKey`, keep all grants
        // cleared, and queue the retired store for background disk cleanup.
        if saved.pendingBrowserWipe == true {
            scopeKey = UUID().uuidString
            writes = [:]
            finishedSetup = false
            choices = [:]
            phoneBrowserEnabled = pendingPhoneBrowserEnabled ?? false
            phoneBrowserProfiles = []
            var wipes = saved.pendingBrowserWipes ?? []
            if let retired = saved.scope, UUID(uuidString: retired) != nil,
               !wipes.contains(where: { $0.scopeKey == retired }) {
                wipes.append(PendingBrowserWipe(scopeKey: retired, profiles: saved.phoneBrowserProfiles ?? []))
            }
            pendingBrowserWipes = wipes
            return
        }
        // These belong to this account, even if the optional read hook is offline.
        if let scope = saved.scope, UUID(uuidString: scope) != nil { scopeKey = scope }
        writes = saved.writes
        finishedSetup = saved.finished
        phoneBrowserEnabled = pendingPhoneBrowserEnabled ?? (saved.phoneBrowserEnabled ?? false)
        phoneBrowserProfiles = Set(saved.phoneBrowserProfiles ?? [])
        pendingBrowserWipes = saved.pendingBrowserWipes ?? []
        if preservePending { return }
        restoreRouteChoices(from: saved)
    }

    /// Reconciles only route-bound source choices once a previously pending plugin probe settles,
    /// preserving any explicit user toggles made while pending without overwriting `finishedSetup` or `writes`.
    func restoreRouteChoices() {
        let explicit = pendingChoices
        pendingChoices.removeAll()
        let explicitBrowser = pendingPhoneBrowserEnabled
        pendingPhoneBrowserEnabled = nil
        if let explicitBrowser {
            phoneBrowserEnabled = explicitBrowser
        }
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            if explicitBrowser == nil {
                phoneBrowserEnabled = saved.phoneBrowserEnabled ?? false
            }
            if phoneBrowserProfiles.isEmpty, let savedProfiles = saved.phoneBrowserProfiles {
                phoneBrowserProfiles = Set(savedProfiles)
            }
            restoreRouteChoices(from: saved, explicit: explicit)
            if explicitBrowser != nil { _ = persist() }
        } else if !explicit.isEmpty || explicitBrowser != nil {
            for (source, enabled) in explicit { choices[source] = enabled }
            _ = persist()
        }
    }

    private func restoreRouteChoices(from saved: Saved, explicit: [Source: Bool] = [:]) {
        let sameRecipient = saved.route == policy?["revision"]?.stringValue
        for source in Source.allCases {
            if let override = explicit[source] {
                choices[source] = override
            } else {
                let choice = saved.choices[source.rawValue]
                choices[source] = sameRecipient || choice == false ? choice : nil
            }
        }
        // A grant to the old recipient cannot revive if the route comes back.
        if !sameRecipient {
            persistRevocation()
        } else if !explicit.isEmpty {
            _ = persist()
        }
    }

    func persist() -> Bool {
        guard live else { return false }
        guard let file else { return true }
        do {
            let latest = writes.sorted { $0.value.created > $1.value.created }.prefix(100)
            let route: String?
            var encodedChoices: [String: Bool]
            // While a transient plugin probe is still pending, never re-bind or erase
            // previously saved route/choices on disk; only persist explicit revocations immediately.
            if pluginPending {
                if let existingData = try? Data(contentsOf: file),
                   let existing = try? JSONDecoder().decode(Saved.self, from: existingData) {
                    route = existing.route
                    encodedChoices = existing.choices
                } else {
                    route = nil
                    encodedChoices = [:]
                }
                for (source, enabled) in pendingChoices where !enabled {
                    encodedChoices[source.rawValue] = false
                }
            } else {
                route = policy?["revision"]?.stringValue
                encodedChoices = Dictionary(uniqueKeysWithValues: choices.map { ($0.key.rawValue, $0.value) })
            }
            let saved = Saved(scope: scopeKey, route: route,
                              choices: encodedChoices,
                              finished: finishedSetup,
                              writes: Dictionary(uniqueKeysWithValues: latest.map { ($0.key, $0.value) }),
                              phoneBrowserEnabled: phoneBrowserEnabled,
                              phoneBrowserProfiles: phoneBrowserProfiles.isEmpty ? nil : Array(phoneBrowserProfiles).sorted(),
                              pendingBrowserWipe: nil,
                              pendingBrowserWipes: pendingBrowserWipes.isEmpty ? nil : pendingBrowserWipes,
                              installID: gatewayInstallID,
                              account: gatewayAccount)
            try JSONEncoder().encode(saved).write(to: file, options: [.atomic, .completeFileProtection])
            return true
        } catch { return false }
    }

    // If a revocation cannot be saved, discard the old grant instead of
    // silently restoring it when the app next launches.
    func persistRevocation() {
        guard live, !persist(), let file else { return }
        try? FileManager.default.removeItem(at: file)
    }

    public func refreshPermissions() {
        guard let store, live else { return }
        let before = choices
        for source in Source.allCases { update(source, permission: store.permission(source)) }
        if before != choices { persistRevocation() }
    }

    /// Inactive is normal while Apple's sheet is on screen. A trip to the
    /// background, a new roster, or leaving the chat invalidates the request.
    public func connect(_ source: Source, stillHere: @escaping @MainActor () -> Bool = { true }) async {
        guard let store, live, active, requesting == nil, stillHere() else { return }
        let start = generation
        requesting = source
        defer { requesting = nil }
        if store.permission(source) == .unknown { await store.request(source) }
        refreshPermissions()
        guard live, active, generation == start, stillHere(), !Task.isCancelled else { return }
        choose(source, enabled: true)
        _ = persist()
    }

    func reserve(_ key: String) -> Bool {
        guard writes[key] == nil else { return false }
        writes[key] = DeviceWrite()
        guard persist() else { writes[key] = nil; return false }
        return true
    }
}

extension RosterModel {
    private struct DevicePluginProbe {
        var supportsPhoneTool = false
        var supportsPhoneBrowser = false
        var policy: JSONValue?
        var destination: String?
        var transientFailure = false
    }

    private static func isTransientPluginError(_ error: any Error) -> Bool {
        switch error {
        case GatewayError.timedOut, GatewayError.connectionLost, GatewayError.notConnected, is URLError:
            return true
        default:
            return false
        }
    }

    private func probeDevicePlugin(
        on client: GatewayClient,
        account: String,
        address: String
    ) async -> DevicePluginProbe {
        var result = DevicePluginProbe()
        guard await client.sessionAuthorityOnceGreeted() else {
            if await !client.isConnected { result.transientFailure = true }
            return result
        }
        do {
            let caps = try await client.request(
                "plugin.hermie-device.capabilities",
                .object(["profile": .string("default")]),
                timeout: .seconds(3)
            )
            if caps["ok"] == .bool(true),
               case .array(let tools)? = caps["tools"],
               tools.contains(.string("hermie_phone")) {
                result.supportsPhoneTool = true
            }
            if caps["ok"] == .bool(true), caps["phone_browser"] == .bool(true) {
                result.supportsPhoneBrowser = true
            }
        } catch {
            if Self.isTransientPluginError(error) { result.transientFailure = true }
        }
        do {
            let policy = try await client.request(
                "plugin.hermie-device.describe",
                .object(["profile": .string("default")]),
                timeout: .seconds(3)
            )
            if let provider = policy["provider"]?.stringValue, let revision = policy["revision"]?.stringValue,
               provider.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) != nil,
               !["auto", "moa", "openrouter"].contains(provider), revision.wholeMatch(of: /[0-9a-f]{64}/) != nil,
               policy == .object(["version": .number(1), "provider": .string(provider), "revision": .string(revision)]) {
                result.destination = "\(account) · \(address) · \(provider)"
                result.policy = policy
            } else if result.supportsPhoneTool {
                result.destination = "\(account) · \(address)"
            }
        } catch {
            if Self.isTransientPluginError(error) { result.transientFailure = true }
            if result.destination == nil && result.supportsPhoneTool {
                result.destination = "\(account) · \(address)"
            }
        }
        return result
    }

    /// Retries a transiently failed device plugin probe on the active connection (or rebuilds
    /// device connections if a signed-in failover moved to a different identity key).
    public func retryPendingDeviceSources() async {
        guard phase == .loaded, let existing = deviceConnections, let store = existing.store else { return }
        let folder = existing.file?.deletingLastPathComponent()
        await startDeviceSources(store, folder: folder, invite: false)
    }

    public func startDeviceSources(_ store: DeviceSourceStore, folder: URL?, invite: Bool) async {
        if let folder { deviceAccessFolder = folder }
        guard phase == .loaded, let client = webClient else { return }
        let load = loadCount
        guard let identity = await client.deviceIdentity() else { return }
        guard !Task.isCancelled, loadCount == load, webClient === client, phase == .loaded else { return }
        if let existing = deviceConnections {
            // If signed-in failover switched to a different URL/identity key, rebuild for the new origin.
            if folder != nil, let currentKey = existing.file?.lastPathComponent, currentKey != identity.key {
                existing.deactivate()
                deviceConnections = nil
            } else {
                // Already started for this identity: only retry if the plugin probe previously failed transiently.
                guard existing.pluginPending, folder != nil, identity.trusted, let address = gatewayAddress else { return }
                let probe = await probeDevicePlugin(on: client, account: identity.account, address: address)
                guard !Task.isCancelled, loadCount == load, webClient === client, phase == .loaded,
                      deviceConnections === existing else { return }
                if !probe.transientFailure {
                    existing.gatewaySupportsPhoneTool = probe.supportsPhoneTool
                    existing.gatewaySupportsPhoneBrowser = probe.supportsPhoneBrowser
                    existing.policy = probe.policy
                    existing.destination = probe.destination
                    existing.pluginPending = false
                    existing.restoreRouteChoices()
                    existing.refreshPermissions()
                }
                return
            }
        }
        let sources = DeviceConnections()
        sources.store = store
        var probe = DevicePluginProbe()
        if folder != nil, identity.trusted, let address = gatewayAddress {
            probe = await probeDevicePlugin(on: client, account: identity.account, address: address)
            if probe.transientFailure && !Task.isCancelled && loadCount == load && webClient === client {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled && loadCount == load && webClient === client {
                    probe = await probeDevicePlugin(on: client, account: identity.account, address: address)
                }
            }
            // Keep policy/destination unset while pending so route grants are never misbound.
            if !probe.transientFailure {
                sources.gatewaySupportsPhoneTool = probe.supportsPhoneTool
                sources.gatewaySupportsPhoneBrowser = probe.supportsPhoneBrowser
                sources.policy = probe.policy
                sources.destination = probe.destination
            }
            sources.pluginPending = probe.transientFailure
        }
        guard !Task.isCancelled, loadCount == load, webClient === client, phase == .loaded, deviceConnections == nil else { return }
        let installID = try? await client.install()
        guard !Task.isCancelled, loadCount == load, webClient === client, phase == .loaded, deviceConnections == nil else { return }
        sources.file = folder?.appendingPathComponent(identity.key)
        sources.gatewayInstallID = installID
        sources.gatewayAccount = identity.account
        sources.restore(preservePending: probe.transientFailure)
        sources.refreshPermissions()
        if !invite { sources.finishedSetup = true }
        else if !probe.transientFailure { _ = sources.persist() }
        // Persist installID/account metadata into the DeviceAccess record and GatewayStore so
        // sign-out (online or offline, LAN or Tailscale) wipes ONLY this gateway account's data.
        if folder != nil {
            self.store.setDeviceAccessIdentity(key: identity.key, installID: installID, account: identity.account)
            if !probe.transientFailure { _ = sources.persist() }
        }
        deviceConnections = sources
        // Reclaim any retired browser stores left behind by a previously interrupted wipe.
        if !sources.pendingBrowserWipes.isEmpty, let clearHook = onClearPhoneBrowserData {
            let orphaned = sources.pendingBrowserWipes
            Task { @MainActor [weak sources] in
                for item in orphaned {
                    let remaining = await clearHook(item.scopeKey, item.profiles)
                    sources?.finishPendingBrowserWipe(scopeKey: item.scopeKey, remainingProfiles: remaining)
                }
            }
        }
    }
}
