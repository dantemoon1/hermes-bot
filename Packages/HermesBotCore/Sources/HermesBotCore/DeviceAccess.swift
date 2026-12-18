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
    }

    func restore(preservePending: Bool = false) {
        guard let file, let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        // These belong to this account, even if the optional read hook is offline.
        if let scope = saved.scope, UUID(uuidString: scope) != nil { scopeKey = scope }
        writes = saved.writes
        finishedSetup = saved.finished
        if preservePending { return }
        restoreRouteChoices(from: saved)
    }

    /// Reconciles only route-bound source choices once a previously pending plugin probe settles,
    /// preserving any explicit user toggles made while pending without overwriting `finishedSetup` or `writes`.
    func restoreRouteChoices() {
        let explicit = pendingChoices
        pendingChoices.removeAll()
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            restoreRouteChoices(from: saved, explicit: explicit)
        } else if !explicit.isEmpty {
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
                              finished: finishedSetup, writes: Dictionary(uniqueKeysWithValues: latest.map { ($0.key, $0.value) }))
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
                sources.policy = probe.policy
                sources.destination = probe.destination
            }
            sources.pluginPending = probe.transientFailure
        }
        guard !Task.isCancelled, loadCount == load, webClient === client, phase == .loaded, deviceConnections == nil else { return }
        sources.file = folder?.appendingPathComponent(identity.key)
        sources.restore(preservePending: probe.transientFailure)
        sources.refreshPermissions()
        if !invite { sources.finishedSetup = true }
        else if !probe.transientFailure { _ = sources.persist() }
        deviceConnections = sources
    }
}
