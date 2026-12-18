import CryptoKit
import Foundation
import Security

// Notifications on the phone: what a gateway's plugin (`Push/plugin`) and a phone share, and
// opening what the plugin sealed. Used by the app and by its notification service extension.

/// What a phone needs to be notified by a gateway: where the relay is, the key that names the
/// gateway to it, and the key that opens the words.
public struct PushPairing: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let relay: URL
    /// 64 hex characters. Whoever has it can register with the relay for this gateway.
    public let installKey: String
    /// 32 bytes.
    public let previewKey: Data

    /// Nil unless all three are what they should be, the relay's address one that the install
    /// key may be sent to: https, or this same device, and nothing after the host.
    public init?(relay: URL, installKey: String, previewKey: Data) {
        guard installKey.utf8.count == 64, installKey.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              previewKey.count == 32, let host = relay.host(), !host.isEmpty,
              relay.scheme == "https" || (relay.scheme == "http" && ["127.0.0.1", "localhost"].contains(host)),
              ["", "/"].contains(relay.path(percentEncoded: true)), relay.user() == nil, relay.password() == nil, relay.query() == nil, relay.fragment() == nil
        else { return nil }
        self.relay = relay
        self.installKey = installKey
        self.previewKey = previewKey
    }

    /// How the relay, and what it sends, names the gateway.
    public var installHash: String {
        SHA256.hash(data: Data(installKey.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public var description: String { "PushPairing(\(relay.host() ?? ""), keys: hidden)" }
    public var debugDescription: String { description }
}

/// The chat a notification is about, which a tap opens.
public enum PushTarget: Hashable, Sendable, Codable {
    case bot(String)
    case group(String)
    /// A regular chat, by its session; `root` is the session it began as, where it has gone
    /// on in another.
    case chat(String, root: String?)

    /// Matches the plugin's chat.to. The root is for local navigation only.
    public var destination: String {
        switch self {
        case .bot(let id): "bot:" + id
        case .group(let id): "group:" + id
        case .chat(let id, _): "chat:" + id
        }
    }

    init?(_ text: String, root: String?) {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let id = String(text[text.index(after: colon)...])
        guard !id.isEmpty, id.utf8.count <= 256 else { return nil }
        switch text[..<colon] {
        case "bot": self = .bot(id)
        case "group": self = .group(id)
        case "chat": self = .chat(id, root: root)
        default: return nil
        }
    }

    /// Whether this is the regular chat listed as `id`, which began as `listedRoot`.
    public func isChat(_ id: String, root listedRoot: String?) -> Bool {
        guard case .chat(let session, let root) = self else { return false }
        return id == session || id == root || (listedRoot != nil && (listedRoot == session || listedRoot == root))
    }
}

/// What a notification says, once opened.
public struct PushWords: Equatable, Sendable {
    public let title: String
    public let body: String
    public let target: PushTarget?
    /// The gateway's question id, when known. Only a hint for finding it in the live chat.
    public let request: String?
    /// The order, booking, email or event card the words are about: the app's own
    /// 12-hex reference, so a tap can open on it. Anything else is ignored.
    public let card: String?

    private struct Sealed: Decodable {
        let v: Int
        let title: String
        let body: String
        let to: String?
        let root: String?
        let request: String?
        let card: String?

        private enum CodingKeys: String, CodingKey { case v, title, body, to, root, request, card }

        init(from decoder: Decoder) throws {
            let words = try decoder.container(keyedBy: CodingKeys.self)
            v = try words.decode(Int.self, forKey: .v)
            title = try words.decode(String.self, forKey: .title)
            body = try words.decode(String.self, forKey: .body)
            to = try words.decodeIfPresent(String.self, forKey: .to)
            root = try words.decodeIfPresent(String.self, forKey: .root)
            request = try words.decodeIfPresent(String.self, forKey: .request)
            // A link the phone cannot use never costs it the words.
            card = (try? words.decodeIfPresent(String.self, forKey: .card)) ?? nil
        }
    }

    static func isCard(_ value: String) -> Bool {
        value.utf8.count == 12 && value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// Opens what the plugin sealed (`Push/plugin/hermes_bot_push/sealing.py`): base64 of a
    /// 12-byte nonce, the words and a 16-byte tag, for this gateway alone.
    public init?(opening sealed: String, with pairing: PushPairing) {
        guard let data = Data(base64Encoded: sealed), let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(
                box, using: SymmetricKey(data: pairing.previewKey),
                authenticating: Data("hermes-bot-preview-v1:\(pairing.installHash)".utf8)),
              let words = try? JSONDecoder().decode(Sealed.self, from: plain), words.v == 1,
              !words.title.isEmpty, !words.body.isEmpty
        else { return nil }
        title = words.title
        body = words.body
        target = words.to.flatMap { PushTarget($0, root: words.root) }
        request = words.request.flatMap { $0.isEmpty ? nil : $0 }
        card = words.card.flatMap { Self.isCard($0) ? $0 : nil }
    }

    /// Opens what came with a notification, if it came from the gateway this phone is paired with.
    public init?(in notification: [AnyHashable: Any], from store: some PushStoring) {
        guard let sealed = notification["sealed"] as? String, let hash = notification["install_hash"] as? String,
              let pairing = store.registration?.pairing, pairing.installHash == hash
        else { return nil }
        self.init(opening: sealed, with: pairing)
    }
}

/// A phone registered with a relay, to be notified by one gateway.
public struct PushRegistration: Codable, Equatable, Sendable {
    public let pairing: PushPairing
    /// What the gateway is known by on this phone: its own id for its install, the same
    /// however it is reached, or its address where it gives none.
    public let gateway: String
    /// What Apple calls this phone, in hex.
    public let token: String

    public init(pairing: PushPairing, gateway: String, token: String) {
        self.pairing = pairing
        self.gateway = gateway
        self.token = token
    }
}

/// What this device last did to bring a gateway's plugin up to date, for one commit of it.
public struct PluginUpdateNote: Codable, Equatable, Sendable {
    /// The gateway, as a registration names it.
    public let gateway: String
    /// The commit it was given.
    public let reference: String
    /// When it was last put there, or tried: not again for a while. `distantPast` where it
    /// was never tried from here.
    public var tried: Date
    /// The person has been asked once whether to restart Hermes for it: not asked again.
    public var isAsked: Bool

    public init(gateway: String, reference: String, tried: Date, isAsked: Bool = false) {
        self.gateway = gateway
        self.reference = reference
        self.tried = tried
        self.isAsked = isAsked
    }
}

/// Where the phone keeps what it is registered for.
public protocol PushStoring: Sendable {
    /// What this phone is registered for now.
    var registration: PushRegistration? { get }
    /// Those it has left, which their relays have yet to be told of.
    var left: [PushRegistration] { get }
    /// The gateway that turning notifications on was putting the plugin on, as a registration
    /// names it, until Hermes there has taken it up: turning them on again finishes it.
    var unfinished: String? { get }
    func keep(_ registration: PushRegistration?) throws
    func keep(left: [PushRegistration]) throws
    func keep(unfinished: String?) throws
    /// What was last done to update the plugin.
    var update: PluginUpdateNote? { get }
    func keep(update: PluginUpdateNote?) throws
}

/// In the Keychain, in a group the app and its notification extension share: the keys open
/// what is sent to the phone, locked or not, and are of no use on another.
public struct PushKeychain: PushStoring {
    private let service: String
    private let group: String?

    public init(service: String = "HermesBot notifications", group: String?) {
        self.service = service
        self.group = group
    }

    public var registration: PushRegistration? { read("current") }
    public var left: [PushRegistration] { read("left") ?? [] }
    public var unfinished: String? { read("unfinished") }
    public var update: PluginUpdateNote? { read("update") }

    public func keep(_ registration: PushRegistration?) throws { try write(registration, as: "current") }
    public func keep(left: [PushRegistration]) throws { try write(left.isEmpty ? nil : left, as: "left") }
    public func keep(unfinished: String?) throws { try write(unfinished, as: "unfinished") }
    public func keep(update: PluginUpdateNote?) throws { try write(update, as: "update") }

    private func item(_ account: String) -> [CFString: Any] {
        var item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        if let group { item[kSecAttrAccessGroup] = group }
        return item
    }

    private func read<Value: Decodable>(_ account: String) -> Value? {
        var query = item(account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    private func write(_ value: (some Encodable)?, as account: String) throws {
        guard let value else {
            let status = SecItemDelete(item(account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw GatewayStore.Failure.keychain(status) }
            return
        }
        let new: [CFString: Any] = [
            kSecValueData: try JSONEncoder().encode(value),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(item(account) as CFDictionary, new as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item(account).merging(new) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GatewayStore.Failure.keychain(status) }
    }
}

/// The relay that passes notifications on to Apple (`Push/relay`). What it is sent holds the
/// install key in the address, so no redirect is followed and nothing of it is logged.
public struct PushRelay: Sendable {
    public enum Failure: Error, Equatable {
        case unreachable
        /// It would not have it, whoever asks again.
        case refused(Int)
    }

    private let session: URLSession

    public init(session: URLSession? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        self.session = session ?? URLSession(configuration: configuration)
    }

    /// Asks to be notified; asked again, it changes nothing.
    public func register(_ registration: PushRegistration, app: String, sandbox: Bool) async throws {
        var request = request(for: registration.pairing, "devices")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode([
            "device_token": registration.token, "bundle_id": app, "environment": sandbox ? "sandbox" : "production",
        ])
        try await send(request)
    }

    /// Asks to be notified no more.
    public func leave(_ registration: PushRegistration) async throws {
        var request = request(for: registration.pairing, "devices", registration.token)
        request.httpMethod = "DELETE"
        try await send(request)
    }

    /// Same opaque id as sealing.opaque_id("thread", chat.to, mine) in the plugin.
    /// The relay never receives a bot name, room or session identifier.
    public func track(_ registration: PushRegistration, token: Data, target: PushTarget, began: Date) async throws {
        struct Body: Encodable {
            let device_token: String
            let activity_token: String
            let thread_id: String
            let started_at: Int
        }
        let key = SHA256.hash(data: Data(("hermes-bot-ids-v1:" + registration.pairing.installKey).utf8))
        let thread = HMAC<SHA256>.authenticationCode(
            for: Data(("thread:" + target.destination).utf8), using: SymmetricKey(data: Data(key)))
        let body = Body(device_token: registration.token, activity_token: Self.hex(token),
                        thread_id: Self.hex(Data(thread.prefix(16))), started_at: Int(began.timeIntervalSince1970 * 1000))
        var request = request(for: registration.pairing, "activities")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        try await send(request)
    }

    public func untrack(_ registration: PushRegistration, token: Data) async throws {
        var request = request(for: registration.pairing, "activities", Self.hex(token))
        request.httpMethod = "DELETE"
        try await send(request)
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func request(for pairing: PushPairing, _ path: String...) -> URLRequest {
        var url = pairing.relay.appending(components: "installs", pairing.installKey)
        for part in path { url.append(component: part) }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    private func send(_ request: URLRequest) async throws {
        let status: Int
        do {
            let (_, response) = try await session.data(for: request, delegate: NoRedirects())
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure.unreachable
        }
        switch status {
        case 200..<300: return
        case 400..<429, 430..<500: throw Failure.refused(status)
        default: throw Failure.unreachable
        }
    }
}

/// A plugin's version as it names itself, `major.minor.patch`, compared part by part. Anything
/// after the numbers (`-dev`, `+local`) is passed over; one with no numbers is no version.
public struct PluginVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let parts: [Int]

    public init?(_ text: String?) {
        guard let text = text?.trimmingCharacters(in: .whitespaces) else { return nil }
        var parts: [Int] = []
        for piece in text.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false) {
            let digits = piece.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, digits.count <= 9, let number = Int(digits) else { break }
            parts.append(number)
            guard digits.count == piece.count else { break }
        }
        guard !parts.isEmpty else { return nil }
        self.parts = parts + Array(repeating: 0, count: 3 - parts.count)
    }

    public static func < (one: PluginVersion, other: PluginVersion) -> Bool { one.parts.lexicographicallyPrecedes(other.parts) }
    public var description: String { parts.map(String.init).joined(separator: ".") }
}

/// A copy of a plugin on a gateway's disk.
public struct PluginCopy: Sendable, Equatable {
    /// Nil for one that names no version: from before versions were named.
    public let version: PluginVersion?

    public init(version: PluginVersion?) { self.version = version }
}

/// What a plugin's install said.
public struct PluginInstalled: Sendable, Equatable {
    /// What runs the gateway's bots has taken the plugin up already: no restart is needed.
    public let isTakenUp: Bool
    /// Hermes said outright that it is not: a restart is required, its gateway did not reload, or
    /// the plugin failed to load. An answer that says none of it says nothing either way.
    public let saysNotTakenUp: Bool
}

extension GatewayClient {
    /// The plugin's name on a gateway.
    public static let pushPluginName = "hermes-bot-push"

    /// What the gateway's plugin gives a phone to be notified with; nil where the gateway has
    /// no such plugin.
    public func pushPairing() async throws -> PushPairing? {
        try await pushPlugin()?.pairing
    }

    /// The same, with the version the plugin says (from 0.2.0 what is on disk, read each time;
    /// before, the version it was loaded as, not what was installed since; nil where it says
    /// none), and from 0.2.0 the one that the gateway Hermes's restart restarts runs, where the
    /// plugin can prove it (nil is not known, never old).
    public func pushPlugin() async throws -> (pairing: PushPairing, version: PluginVersion?, running: PluginVersion?)? {
        guard let answer = try await sendHTTP("GET", "/api/plugins/\(Self.pushPluginName)/pairing", as: "push.pairing") else { return nil }
        guard answer["payload_version"] == .number(1),
              let relay = answer["relay_url"]?.stringValue.flatMap(URL.init(string:)),
              let installKey = answer["install_key"]?.stringValue,
              let previewKey = answer["preview_key"]?.stringValue.flatMap({ Data(base64Encoded: $0) }),
              let pairing = PushPairing(relay: relay, installKey: installKey, previewKey: previewKey)
        else { throw GatewayError.unexpectedReply(method: "push.pairing") }
        return (pairing, PluginVersion(answer["plugin_version"]?.stringValue), PluginVersion(answer["running_version"]?.stringValue))
    }

    /// What Hermes has on disk of the plugin named, from its inventory of every plugin it has,
    /// turned off and hidden included (`/api/dashboard/plugins/hub`, read from disk, kept for a
    /// few seconds and read again after an install): nil where it has none, a copy with nil for
    /// one that names no version. Thrown where the inventory cannot be had, which says nothing
    /// of what is there; `unsupported` where Hermes has none.
    public func pluginInventory(named name: String) async throws -> PluginCopy? {
        guard let answer = try await sendHTTP("GET", "/api/dashboard/plugins/hub", as: "plugins.hub") else {
            throw GatewayError.unsupported(method: "plugins.hub")
        }
        guard case .array(let plugins)? = answer["plugins"] else { throw GatewayError.unexpectedReply(method: "plugins.hub") }
        let copies = plugins.filter { $0["name"]?.stringValue == name }
        guard !copies.isEmpty else { return nil }
        let versions = copies.map { PluginVersion($0["version"]?.stringValue) }
        // Where one copy names no version and another does, the one that does: never older.
        return PluginCopy(version: versions.compactMap { $0 }.max())
    }

    /// Puts a plugin on the gateway, over any copy already there, and turns it on. Hermes takes
    /// an install over one from the same place as an update: it replaces the plugin's files and
    /// keeps what the plugin keeps of its own elsewhere. `reference` is the one commit of it to
    /// take, in full.
    public func installPlugin(from address: String, at reference: String) async throws -> PluginInstalled {
        let asked: [String: JSONValue] = ["identifier": .string(address), "ref": .string(reference), "force": .bool(true), "enable": .bool(true)]
        // It fetches the plugin before it answers.
        guard let answer = try await sendHTTP(
            "POST", "/api/dashboard/agent-plugins/install", body: .object(asked), as: "plugins.install", timeout: 120)
        else { throw GatewayError.unsupported(method: "plugins.install") }
        guard answer["ok"] == .bool(true), answer["enabled"] != .bool(false) else {
            throw GatewayError.unexpectedReply(method: "plugins.install")
        }
        // Hermes reloads its plugins and says so even where one of them then failed to load,
        // or needs what only a restart gives it: taken up only where it says neither.
        let loadError = answer["activation"]?["load_error"]
        let isLoadError = loadError != nil && loadError != .null
        return PluginInstalled(
            isTakenUp: answer["gateway_reloaded"] == .bool(true) && answer["restart_required"] != .bool(true) && !isLoadError,
            saysNotTakenUp: answer["restart_required"] == .bool(true) || answer["gateway_reloaded"] == .bool(false) || isLoadError)
    }

    /// Whether the part of Hermes that runs apart from its dashboard is running; nil when the
    /// gateway does not say.
    public func gatewayIsRunning() async -> Bool? {
        guard let status = try? await sendHTTP("GET", "/api/status", as: "status"), case .bool(let running)? = status["gateway_running"] else { return nil }
        return running
    }

    public enum Restart: Sendable { case underWay, done, failed }

    /// How the last restart asked for is going. One whose end Hermes cannot say counts as done:
    /// what would have said it was itself restarted.
    public func gatewayRestart() async throws -> Restart {
        let answer = try await sendHTTP("GET", "/api/actions/gateway-restart/status", as: "gateway.restart")
        if answer?["running"] == .bool(true) { return .underWay }
        guard case .number(let code)? = answer?["exit_code"] else { return .done }
        return code == 0 ? .done : .failed
    }

    /// Restarts Hermes, interrupting any bot at work. It answers before it has.
    public func restartGateway() async throws {
        guard try await sendHTTP("POST", "/api/gateway/restart", as: "gateway.restart") != nil else {
            throw GatewayError.unsupported(method: "gateway.restart")
        }
    }
}
