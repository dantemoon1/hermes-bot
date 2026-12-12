import Foundation
import HermesKit

/// One of our plugins on the gateway: what is installed there, what this app needs, putting it
/// there or bringing it up to date, and restarting Hermes so that what runs the bots takes it up.
/// Notifications are the first to use it (`PushModel`); another capability of the same plugin,
/// or another plugin, would use it the same way.
///
/// Only ever forwards, and only on evidence: a copy is put over only where it is known to be older
/// than this app needs, so two devices with different versions of the app never move the
/// gateway back and forth, and a copy that cannot be seen is left alone.
public struct GatewayPlugin: Sendable {
    /// Where a gateway gets the plugin: an address Hermes installs from, the one commit to
    /// take, in full, and the version that commit is. It runs on the person's own host, so
    /// whatever the address holds later is not what is installed.
    public struct Source: Sendable, Equatable {
        public let address: String
        public let reference: String
        /// What the commit says it is; nil where this copy of the app is not told, which
        /// installs the plugin where there is none and never updates it.
        public let version: PluginVersion?

        public init?(address: String?, reference: String?, version: String? = nil) {
            guard let address = address?.trimmingCharacters(in: .whitespaces), let url = URL(string: address),
                  url.scheme == "https", url.host()?.isEmpty == false, url.user() == nil, url.password() == nil
            else { return nil }
            guard let reference = reference?.trimmingCharacters(in: .whitespaces), reference.utf8.count == 40,
                  reference.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return nil }
            self.address = address
            self.reference = reference
            self.version = PluginVersion(version)
        }
    }

    /// Its name on a gateway, as Hermes's list of dashboard plugins gives it.
    public let name: String
    public let source: Source

    public init(name: String, source: Source) {
        self.name = name
        self.source = source
    }

    /// From this version on, the plugin's own route reads what is on disk each time it is
    /// asked, and says what the gateway Hermes's restart restarts runs, where it can prove it.
    public static let readsItsDisk = PluginVersion("0.2.0")!

    /// What the plugin's route says, where it answers.
    public struct Said: Sendable, Equatable {
        public let version: PluginVersion?
        public let running: PluginVersion?

        public init(version: PluginVersion?, running: PluginVersion?) {
            self.version = version
            self.running = running
        }

        /// The version on disk, where the route is one that reads it.
        var onDisk: PluginVersion? { version.flatMap { $0 >= GatewayPlugin.readsItsDisk ? $0 : nil } }
    }

    /// What is on disk: from the plugin's own route where it is one that reads the disk, and
    /// otherwise from Hermes's inventory of every plugin it has, turned off and hidden included.
    /// Nil where there is no copy. Throws where it cannot be known: then nothing is put over it.
    public func installed(on client: GatewayClient, said: Said?) async throws -> PluginCopy? {
        if let onDisk = said?.onDisk { return PluginCopy(version: onDisk) }
        return try await client.pluginInventory(named: name)
    }

    /// Whether the copy there is older than this app needs: only for a copy known to be. One
    /// that names no version is from before versions were named, so older.
    public func isOutdated(_ copy: PluginCopy?) -> Bool {
        guard let needed = source.version, let copy else { return false }
        return copy.version.map { $0 < needed } ?? true
    }

    /// Whether the copy there is newer than this app knows of, and so never to be put over.
    public func isNewer(_ copy: PluginCopy?) -> Bool {
        guard let needed = source.version, let installed = copy?.version else { return false }
        return installed > needed
    }

    /// Whether Hermes's gateway, as the plugin proves, runs at least what this app needs. False
    /// where that is not known.
    public func isRunning(_ said: Said?) -> Bool {
        guard let needed = source.version, let running = said?.running else { return false }
        return running >= needed
    }

    /// Whether a restart is owed: what this app needs is on disk, and the gateway that
    /// Hermes's restart restarts is proved to run an older one. Worked out afresh from what the
    /// route says each time it is read, never kept. Where the route cannot say what runs, it
    /// says nothing here: what Hermes answered to an install this app made is heeded instead.
    public func owesRestart(_ said: Said?) -> Bool {
        guard let needed = source.version, let onDisk = said?.onDisk, onDisk >= needed, let running = said?.running else { return false }
        return running < needed
    }

    /// Puts the plugin's commit on the gateway, over what is there: Hermes replaces its files
    /// and keeps what it keeps of its own elsewhere.
    public func install(on client: GatewayClient) async throws -> PluginInstalled {
        try await client.installPlugin(from: source.address, at: source.reference)
    }

    /// Whether, after an install (nil: none was made), Hermes must be restarted for what runs its
    /// bots to take the plugin up. Where only its dashboard runs, the dashboard took it up as it
    /// installed it. For turning on, where the person asked for it: an answer that says nothing
    /// counts as not taken up. The update in the background asks more (`saysNotTakenUp`).
    public func needsRestart(after install: PluginInstalled?, on client: GatewayClient) async -> Bool {
        guard install?.isTakenUp != true else { return false }
        return await client.gatewayIsRunning() != false
    }

    /// Restarts Hermes, interrupting any bot at work, and waits until it is back: its restart
    /// over and `ready` answering. What answers for Hermes on the web may not be what restarts,
    /// so its answering alone does not say it has.
    public func restart<Ready: Sendable>(
        on client: GatewayClient, delays: [Duration], until ready: @Sendable () async -> Ready?
    ) async throws -> Ready {
        try await client.restartGateway()
        var found: Ready?
        for delay in delays {
            try await Task.sleep(for: delay)
            // Only how it stands at the end counts: it may answer before it has stopped.
            found = nil
            guard let restart = try? await client.gatewayRestart() else { continue }
            guard restart != .failed else { throw GatewayError.unexpectedReply(method: "gateway.restart") }
            guard let answer = await ready(), await client.gatewayIsRunning() != false else { continue }
            found = answer
            if restart == .done { return answer }
        }
        // Where nothing keeps Hermes running for the person, what restarted it stays to run it.
        guard let found else { throw GatewayError.timedOut(method: "gateway.restart") }
        return found
    }

    /// Restarts Hermes for an update the plugin says it owes, and waits until the plugin proves
    /// the gateway runs what this app needs: that alone says it is done, whatever else answers.
    public func restartForUpdate(
        on client: GatewayClient, delays: [Duration], installKey: String
    ) async throws -> PushPairing {
        try await client.restartGateway()
        for delay in delays {
            try await Task.sleep(for: delay)
            guard let said = try? await client.pushPlugin(), said.pairing.installKey == installKey,
                  isRunning(Said(version: said.version, running: said.running))
            else { continue }
            return said.pairing
        }
        throw GatewayError.timedOut(method: "gateway.restart")
    }
}
