import Foundation

/// One plugin Hermes has, as its own plugins hub lists it (`/api/dashboard/plugins/hub`):
/// built in, installed by the person, or one of ours.
public struct HermesPlugin: Sendable, Equatable, Identifiable {
    public enum Status: Sendable, Equatable {
        /// Turned on and loaded.
        case on
        /// Turned off.
        case off
        /// Neither: installed but never turned on.
        case inactive
    }

    public let name: String
    /// Empty where the plugin names none.
    public let version: String
    public let summary: String
    /// `bundled`, `user`, `git`, `project` or `entrypoint`.
    public let source: String
    public let status: Status
    public let canRemove: Bool
    public let canUpdate: Bool

    public var id: String { name }
    public var isBuiltIn: Bool { source == "bundled" }
    public var isOn: Bool { status == .on }

    public init(name: String, version: String = "", summary: String = "", source: String = "user",
                status: Status = .on, canRemove: Bool = true, canUpdate: Bool = false) {
        self.name = name
        self.version = version
        self.summary = summary
        self.source = source
        self.status = status
        self.canRemove = canRemove
        self.canUpdate = canUpdate
    }
}

/// A question Hermes asks before it updates a plugin, answered by the person.
public struct PluginReview: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// The update asks for more than the plugin had: new tools, hooks or access.
        case newPermissions
        /// Hermes's security scan wants a look before it goes ahead.
        case caution
        /// Hermes's security scan refused it, whatever the person says.
        case dangerous
    }

    public let kind: Kind
    /// What is new, or what the scan found, one line each.
    public let lines: [String]

    public init(kind: Kind, lines: [String]) {
        self.kind = kind
        self.lines = lines
    }

    /// Whether going ahead is the person's to choose.
    public var canGoAhead: Bool { kind != .dangerous }
}

/// Hermes asked a question before updating: nothing has changed yet.
public struct PluginNeedsReview: Error, Sendable, Equatable {
    public let review: PluginReview
}

extension GatewayClient {
    /// Every plugin Hermes has for its main profile, turned off and hidden included.
    public func plugins() async throws -> [HermesPlugin] {
        guard let answer = try await sendHTTP("GET", "/api/dashboard/plugins/hub", as: "plugins.hub") else {
            throw GatewayError.unsupported(method: "plugins.hub")
        }
        guard case .array(let rows)? = answer["plugins"] else { throw GatewayError.unexpectedReply(method: "plugins.hub") }
        return rows.compactMap { row in
            guard let name = row["name"]?.stringValue, !name.isEmpty else { return nil }
            let status: HermesPlugin.Status = switch row["runtime_status"]?.stringValue {
            case "enabled": .on
            case "disabled": .off
            default: .inactive
            }
            return HermesPlugin(
                name: name,
                version: row["version"]?.stringValue ?? "",
                summary: row["description"]?.stringValue ?? "",
                source: row["source"]?.stringValue ?? "",
                status: status,
                canRemove: row["can_remove"] == .bool(true),
                canUpdate: row["can_update_git"] == .bool(true))
        }
    }

    /// Turns a plugin on or off. True where Hermes must restart for its bots to see the change.
    public func setPlugin(_ name: String, on: Bool) async throws -> Bool {
        try await changePlugin("POST", name, suffix: on ? "/enable" : "/disable", as: on ? "plugins.enable" : "plugins.disable")
    }

    /// Takes the latest of a plugin installed from git. True where Hermes must restart. Throws
    /// `PluginNeedsReview` where Hermes asks first; `approving` is the person's answer to it.
    public func updatePlugin(_ name: String, approving review: PluginReview.Kind? = nil) async throws -> Bool {
        let body: JSONValue? = switch review {
        case .newPermissions: .object(["accept_capabilities": .bool(true)])
        case .caution: .object(["force": .bool(true)])
        case .dangerous, nil: nil
        }
        return try await changePlugin("POST", name, suffix: "/update", body: body, as: "plugins.update")
    }

    /// Deletes a plugin the person installed. True where Hermes must restart.
    public func removePlugin(_ name: String) async throws -> Bool {
        try await changePlugin("DELETE", name, suffix: "", as: "plugins.remove")
    }

    private func changePlugin(_ httpMethod: String, _ name: String, suffix: String, body: JSONValue? = nil, as method: String) async throws -> Bool {
        // Names may hold a slash (`platforms/photon`): Hermes takes the rest of the path as the name.
        let escaped = name.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? String($0)
        }.joined(separator: "/")
        guard let answer = try await sendHTTP(httpMethod, "/api/dashboard/agent-plugins/\(escaped)\(suffix)", body: body, as: method, timeout: 120) else {
            throw GatewayError.unsupported(method: method)
        }
        // Hermes asks the person first, and changed nothing.
        if answer["consent_required"] == .bool(true) {
            let lines = Self.list(answer["delta_lines"]).compactMap(\.stringValue)
            throw PluginNeedsReview(review: PluginReview(kind: .newPermissions, lines: lines))
        }
        if answer["scan_blocked"] == .bool(true) {
            let findings = Self.list(answer["scan_findings"])
            // What each finding does, once each; the file and line mean nothing to most people.
            var lines: [String] = []
            for finding in findings {
                guard let text = finding["description"]?.stringValue, !text.isEmpty, !lines.contains(text) else { continue }
                lines.append(text)
            }
            let kind: PluginReview.Kind = answer["scan_verdict"]?.stringValue == "caution" ? .caution : .dangerous
            throw PluginNeedsReview(review: PluginReview(kind: kind, lines: lines))
        }
        guard answer["ok"] != .bool(false) else { throw GatewayError.unexpectedReply(method: method) }
        return answer["restart_required"] == .bool(true)
    }

    private static func list(_ value: JSONValue?) -> [JSONValue] {
        if case .array(let items)? = value { return items }
        return []
    }
}
