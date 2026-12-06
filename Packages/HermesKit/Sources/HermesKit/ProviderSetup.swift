import Foundation

/// A provider the gateway can be signed in to or given a key for while it has none.
public struct SetupProvider: Identifiable, Equatable, Sendable {
    public enum Way: Equatable, Sendable {
        case deviceCode, pastedCode, key(env: String)
    }

    public let id: String
    public let name: String
    public let way: Way
    public let helpURL: URL?

    public init(id: String, name: String, way: Way, helpURL: URL? = nil) {
        self.id = id
        self.name = name
        self.way = way
        self.helpURL = helpURL
    }
}

/// How a browser sign-in begins. The codes are never written out: their descriptions are redacted.
public enum SignInStart: Equatable, Sendable, CustomStringConvertible {
    case deviceCode(session: String, code: String, page: URL, pollEvery: Duration)
    case pastedCode(session: String, page: URL, pollEvery: Duration)

    public var description: String {
        switch self {
        case .deviceCode(let session, _, let page, let pollEvery):
            "deviceCode(session: \(session), code: <redacted>, page: \(page), pollEvery: \(pollEvery))"
        case .pastedCode(let session, let page, let pollEvery):
            "pastedCode(session: \(session), page: \(page), pollEvery: \(pollEvery))"
        }
    }

    public var session: String {
        switch self {
        case .deviceCode(let session, _, _, _), .pastedCode(let session, _, _): session
        }
    }

    public var page: URL {
        switch self {
        case .deviceCode(_, _, let page, _), .pastedCode(_, let page, _): page
        }
    }

    public var pollEvery: Duration {
        switch self {
        case .deviceCode(_, _, _, let pollEvery), .pastedCode(_, _, let pollEvery): pollEvery
        }
    }
}

public enum SignInStatus: Equatable, Sendable {
    case pending, approved(model: String?), failed(String?), expired, cancelled
}

public enum KeyCheck: Equatable, Sendable {
    case accepted, refused(String), notChecked
}

extension GatewayClient {
    /// Whether the gateway has any model provider configured. Unsupported on a gateway
    /// that does not know `setup.status`, which callers treat as there being nothing to show.
    public func providerIsConfigured() async throws -> Bool {
        let result = try await outOfSync("setup.status") {
            try await request("setup.status")
        }
        guard case .bool(let configured)? = result["provider_configured"] else {
            throw GatewayError.unexpectedReply(method: "setup.status")
        }
        guard configured else { return false }
        // A fresh install's example config can satisfy setup.status without any credentials.
        // A gateway too old for the stricter call is taken at setup.status's word.
        let runtime = try? await outOfSync("setup.runtime_check") {
            try await request("setup.runtime_check")
        }
        if let runtime, case .bool(let serving)? = runtime["ok"] {
            return serving
        }
        return true
    }

    /// The providers that can be connected from the app: browser sign-ins first (Nous first),
    /// then API-key providers. OAuth ways that leave the gateway (`external`) are not offered.
    public func setupProviders() async throws -> [SetupProvider] {
        async let oauthRead = sendHTTP("GET", "/api/providers/oauth", as: "providers.oauth")
        let options = try await outOfSync("model.options") {
            try await request("model.options", .object(["include_unconfigured": .bool(true)]), timeout: .seconds(20))
        }

        var signingIn: [SetupProvider] = []
        if let oauth = try? await oauthRead, case .array(let rows)? = oauth["providers"] {
            for row in rows {
                guard let id = row["id"]?.stringValue, !id.isEmpty,
                      let flow = row["flow"]?.stringValue,
                      flow == "device_code" || flow == "pkce"
                else { continue }
                let name = row["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? id
                let help = row["docs_url"]?.stringValue.flatMap(Self.webURL)
                signingIn.append(SetupProvider(
                    id: id, name: name,
                    way: flow == "device_code" ? .deviceCode : .pastedCode,
                    helpURL: help))
            }
        }
        signingIn = signingIn.filter { $0.id == "nous" } + signingIn.filter { $0.id != "nous" }
        let signInIDs = Set(signingIn.map(\.id))

        var keys: [SetupProvider] = []
        if case .array(let rows)? = options["providers"] {
            for row in rows {
                guard row["authenticated"] == .bool(false),
                      row["auth_type"]?.stringValue == "api_key",
                      let slug = row["slug"]?.stringValue, !slug.isEmpty,
                      !signInIDs.contains(slug),
                      let env = row["key_env"]?.stringValue, !env.isEmpty
                else { continue }
                let name = row["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? slug
                let help = (row["docs_url"]?.stringValue ?? row["help_url"]?.stringValue).flatMap(Self.webURL)
                keys.append(SetupProvider(id: slug, name: name, way: .key(env: env), helpURL: help))
            }
        }
        return signingIn + keys
    }

    /// Starts a browser sign-in. A device-code flow returns the code to type; a pkce flow
    /// returns the page to open, and its code is pasted back when the loopback redirect does not finish it.
    public func startSignIn(_ provider: String) async throws -> SignInStart {
        let path = "/api/providers/oauth/\(Self.escaped(provider))/start"
        guard let result = try await sendHTTP("POST", path, body: .object([:]), as: "oauth.start") else {
            throw GatewayError.unsupported(method: "oauth.start")
        }
        guard let session = result["session_id"]?.stringValue, !session.isEmpty,
              let flow = result["flow"]?.stringValue
        else { throw GatewayError.unexpectedReply(method: "oauth.start") }
        let pollEvery = Self.pollInterval(result)
        switch flow {
        case "device_code":
            guard let code = result["user_code"]?.stringValue, !code.isEmpty,
                  let page = result["verification_url"]?.stringValue.flatMap(Self.webURL)
            else { throw GatewayError.unexpectedReply(method: "oauth.start") }
            return .deviceCode(session: session, code: code, page: page, pollEvery: pollEvery)
        case "pkce":
            guard let page = result["auth_url"]?.stringValue.flatMap(Self.webURL) else {
                throw GatewayError.unexpectedReply(method: "oauth.start")
            }
            return .pastedCode(session: session, page: page, pollEvery: pollEvery)
        default:
            throw GatewayError.unexpectedReply(method: "oauth.start")
        }
    }

    /// Where a sign-in has got to. `wait` is the gateway's long-poll: it answers as soon as
    /// the status leaves pending, or when that long is up. A session the gateway has forgotten
    /// is read as expired.
    public func signInStatus(_ provider: String, session: String, wait: Duration = .seconds(20)) async throws -> SignInStatus {
        let path = "/api/providers/oauth/\(Self.escaped(provider))/poll/\(Self.escaped(session))"
        let exact = Double(wait.components.seconds) + Double(wait.components.attoseconds) / 1_000_000_000_000_000_000
        let seconds = max(0, Int(exact.rounded(.up)))
        guard let result = try await sendHTTP("GET", path, query: ["wait": String(seconds)], as: "oauth.poll") else {
            return .expired
        }
        return Self.signInStatus(result)
    }

    /// Hands back the code a pkce sign-in ends with (or the whole callback address pasted).
    public func submitSignInCode(_ code: String, provider: String, session: String) async throws -> SignInStatus {
        let path = "/api/providers/oauth/\(Self.escaped(provider))/submit"
        guard let result = try await sendHTTP("POST", path, body: .object([
            "session_id": .string(session), "code": .string(code),
        ]), as: "oauth.submit") else {
            throw GatewayError.unsupported(method: "oauth.submit")
        }
        return Self.signInStatus(result)
    }

    /// Cancels a sign-in still waiting. Best-effort: leaving the step must never wait on it.
    public func cancelSignIn(session: String) async {
        _ = try? await sendHTTP("DELETE", "/api/providers/oauth/sessions/\(Self.escaped(session))", as: "oauth.cancel")
    }

    /// Asks the provider whether it takes a key before saving it. `notChecked` means the
    /// provider could not be reached to ask, which is not a reason to keep the key out.
    public func checkKey(_ key: String, env: String) async throws -> KeyCheck {
        guard let result = try await sendHTTP("POST", "/api/providers/validate", body: .object([
            "key": .string(env), "value": .string(key),
        ]), as: "providers.validate") else {
            throw GatewayError.unsupported(method: "providers.validate")
        }
        let ok = result["ok"] == .bool(true)
        let reachable = result["reachable"] == .bool(true)
        if ok { return result["reachable"] == .bool(false) ? .notChecked : .accepted }
        if reachable {
            return .refused(result["message"]?.stringValue ?? "The provider refused that key.")
        }
        return .notChecked
    }

    /// Saves an API key for a provider. Returns a model of that provider to give a bot:
    /// the first featured one the saved row carries, else its first.
    public func saveKey(_ key: String, provider: String) async throws -> String? {
        let result = try await outOfSync("model.save_key") {
            try await request("model.save_key", .object(["slug": .string(provider), "api_key": .string(key)]), timeout: .seconds(30))
        }
        guard let row = result["provider"] else { return nil }
        if case .array(let featured)? = row["featured_models"] {
            for model in featured.compactMap(\.stringValue) where !model.isEmpty { return model }
        }
        if case .array(let models)? = row["models"] {
            for model in models {
                if let id = model.stringValue ?? model["id"]?.stringValue, !id.isEmpty { return id }
            }
        }
        return nil
    }

    /// Only a web address may be handed to the browser; anything else from the gateway is no help or no valid sign-in.
    private static func webURL(_ string: String) -> URL? {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private static func signInStatus(_ result: JSONValue) -> SignInStatus {
        switch result["status"]?.stringValue {
        case "approved": .approved(model: result["model"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        case "error": .failed(result["error_message"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        case "expired": .expired
        case "cancelled": .cancelled
        default: .pending
        }
    }

    static func pollInterval(_ result: JSONValue) -> Duration {
        let seconds = result["poll_interval"]?.numberValue ?? 5
        if seconds == .infinity { return .seconds(30) }
        if seconds == -.infinity { return .seconds(1) }
        guard seconds.isFinite else { return .seconds(5) }
        let clamped = min(max(seconds, 1), 30)
        return .milliseconds(Int(clamped * 1000))
    }

    private static func escaped(_ part: String) -> String {
        part.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? part
    }
}
