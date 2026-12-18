import Foundation
import HermesKit
import Observation

/// Settings → Plugins: every plugin Hermes has, ours first, with turning one on or off,
/// updating, removing and the restart some of those need.
@MainActor @Observable
public final class PluginsModel {
    public enum Phase: Equatable { case loading, loaded, failed(String) }

    /// Ours, in the order Settings shows them.
    public nonisolated static let hermie = ["hermie-device", GatewayClient.pushPluginName]

    public private(set) var phase = Phase.loading
    public private(set) var all: [HermesPlugin] = []
    /// Plugins with a change under way.
    public private(set) var busy: Set<String> = []
    /// What went wrong with the last change, if it did.
    public private(set) var problem: String?
    /// A change waits on Hermes restarting before its bots see it.
    public private(set) var needsRestart = false
    public private(set) var isRestarting = false
    /// Questions Hermes asked before updates, waiting on the person's answers, oldest first.
    private var reviews: [Review] = []
    /// The question to put to the person now.
    public var review: Review? { reviews.first }

    public struct Review: Identifiable, Equatable {
        public let plugin: HermesPlugin
        public let question: PluginReview
        public var id: String { plugin.name }

        public var title: String {
            switch question.kind {
            case .newPermissions: "Update \(PluginsModel.title(of: plugin.name))?"
            case .caution: "Hermes flagged this update"
            case .dangerous: "Hermes blocked this update"
            }
        }

        public var message: String {
            let found = question.lines.map { "• " + $0 }.joined(separator: "\n")
            switch question.kind {
            case .newPermissions:
                return found.isEmpty ? "This update asks for more access." : "This update adds:\n" + found
            case .caution:
                let name = PluginsModel.title(of: plugin.name)
                return (found.isEmpty ? "" : "Its security check found:\n\(found)\n\n") + "Update only if you trust \(name)."
            case .dangerous:
                return found.isEmpty ? "Its security check stopped it." : "Its security check found:\n" + found
            }
        }

        /// The button that goes ahead; nil where there is no going ahead.
        public var goAhead: String? {
            switch question.kind {
            case .newPermissions: "Update"
            case .caution: "Update Anyway"
            case .dangerous: nil
            }
        }
    }

    /// The connection this was opened on: a reconnect elsewhere never sends it a change.
    private let client: GatewayClient?
    private let isCurrent: @MainActor () -> Bool
    private let restartDelays: [Duration]

    public init(client: GatewayClient?, isCurrent: @escaping @MainActor () -> Bool = { true },
                restartDelays: [Duration] = Array(repeating: .seconds(2), count: 45)) {
        self.client = client
        self.isCurrent = isCurrent
        self.restartDelays = restartDelays
    }

    /// Whether this still speaks for the connection the app is on.
    public var isCurrentConnection: Bool { client != nil && isCurrent() }

    /// Ours that are there, in our order.
    public var ours: [HermesPlugin] { Self.hermie.compactMap { name in all.first { $0.name == name } } }
    /// Ours that are not there at all.
    public var missing: [String] { Self.hermie.filter { name in !all.contains { $0.name == name } } }
    /// Ones the person installed.
    public var installed: [HermesPlugin] {
        all.filter { !$0.isBuiltIn && !Self.hermie.contains($0.name) }.sorted { Self.title(of: $0.name) < Self.title(of: $1.name) }
    }
    /// Ones that come with Hermes.
    public var builtIn: [HermesPlugin] {
        all.filter { $0.isBuiltIn && !Self.hermie.contains($0.name) }.sorted { Self.title(of: $0.name) < Self.title(of: $1.name) }
    }

    /// What ours do, in our words.
    public nonisolated static let about = [
        "hermie-device": "Lets bots use your Mac and phone, and pay at checkout.",
        GatewayClient.pushPluginName: "Sends bot replies to your phone.",
    ]

    /// What a plugin does: ours in our words, others as Hermes describes them.
    public static func summary(of plugin: HermesPlugin) -> String { about[plugin.name] ?? plugin.summary }

    /// A name to show: ours by what they do, others from the name Hermes has for them.
    public nonisolated static func title(of name: String) -> String {
        switch name {
        case "hermie-device": return "Device access"
        case GatewayClient.pushPluginName: return "Notifications"
        default:
            let words = (name.split(separator: "/").last.map(String.init) ?? name)
                .split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
            guard let first = words.first else { return name }
            return ([first.prefix(1).uppercased() + first.dropFirst()] + words.dropFirst()).joined(separator: " ")
        }
    }

    public func load() async {
        guard let client else { phase = .failed("Not connected."); return }
        do {
            all = try await client.plugins()
            phase = .loaded
            for plugin in ours {
                let state: TelemetryEvent.PluginState = plugin.canUpdate ? .updateAvailable : {
                    switch plugin.status {
                    case .on: .on
                    case .off: .off
                    case .inactive: .inactive
                    }
                }()
                Telemetry.shared.record(.pluginStatus(plugin: .classify(plugin.name), status: state))
            }
            DiagnosticLog.shared.record(.plugins, "loaded \(all.count) plugins")
        } catch GatewayError.unsupported {
            phase = .failed("Update Hermes on your server to manage plugins here.")
        } catch {
            if case .loaded = phase { problem = GatewayProblem.text(for: error) } else { phase = .failed(GatewayProblem.text(for: error)) }
        }
    }

    public func set(_ plugin: HermesPlugin, on: Bool) async {
        await change(plugin) { try await $0.setPlugin(plugin.name, on: on) }
    }

    public func update(_ plugin: HermesPlugin) async {
        await change(plugin) { try await $0.updatePlugin(plugin.name) }
    }

    /// Goes ahead with the update Hermes asked about, or leaves it where it is: the answer
    /// is to that question alone, whatever was asked since.
    public func answer(_ asked: Review, goAhead: Bool) async {
        guard let at = reviews.firstIndex(of: asked) else { return }
        reviews.remove(at: at)
        guard goAhead, asked.question.canGoAhead else { return }
        await change(asked.plugin) { try await $0.updatePlugin(asked.plugin.name, approving: asked.question.kind) }
    }

    public func remove(_ plugin: HermesPlugin) async {
        await change(plugin) { try await $0.removePlugin(plugin.name) }
    }

    /// Restarts Hermes, interrupting any bot at work, and reads the list again once it is back.
    public func restart() async {
        // Not while a change is under way: it may need a restart of its own after this one.
        guard let client, isCurrent(), !isRestarting, busy.isEmpty else { return }
        isRestarting = true
        problem = nil
        defer { isRestarting = false }
        do {
            try await client.restartGateway()
            var isDone = false
            for delay in restartDelays where !isDone {
                try await Task.sleep(for: delay)
                guard let state = try? await client.gatewayRestart() else { continue }
                if state == .failed { throw GatewayError.unexpectedReply(method: "gateway.restart") }
                isDone = state == .done
            }
            // Still owed until Hermes says it is over.
            guard isDone else {
                problem = "Hermes hasn't finished restarting. Try again in a moment."
                return
            }
            needsRestart = false
            await load()
        } catch {
            problem = "Hermes didn't restart. \(GatewayProblem.text(for: error))"
        }
    }

    private func change(_ plugin: HermesPlugin, _ act: (GatewayClient) async throws -> Bool) async {
        guard let client, isCurrent(), !isRestarting, !busy.contains(plugin.name) else { return }
        busy.insert(plugin.name)
        problem = nil
        do {
            // Only where something other than the dashboard runs the bots.
            if try await act(client), await client.gatewayIsRunning() != false { needsRestart = true }
        } catch let asked as PluginNeedsReview {
            reviews.removeAll { $0.plugin.name == plugin.name }
            reviews.append(Review(plugin: plugin, question: asked.review))
        } catch {
            problem = "Couldn't change \(Self.title(of: plugin.name)). \(GatewayProblem.text(for: error))"
        }
        // Free before reading again, so an answer given meanwhile is not turned away.
        busy.remove(plugin.name)
        await load()
    }
}

extension RosterModel {
    /// Plugins on the gateway connected to now: the same while that connection lasts, so a
    /// restart owed is still offered after Settings is closed and opened again.
    public func pluginsModel() -> PluginsModel {
        if let plugins, plugins.isCurrentConnection { return plugins }
        let generation = loadCount, destination = webClient
        let made = PluginsModel(client: destination) { [weak self] in
            guard let self else { return false }
            return self.phase == .loaded && self.loadCount == generation && self.webClient === destination
        }
        plugins = made
        return made
    }
}
