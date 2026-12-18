import Foundation

/// The logos a connection row or a catalog entry can be drawn with: addresses and inline images
/// the gateway gave, best first, which an image loader tries in turn. Only what can be fetched
/// without credentials is kept: an https address with no account, password or secret-looking
/// query in it, or a small raster image inline. A sign-in link is never one, and nothing here
/// is ever sent anywhere with a token.
///
/// What Hermes gives (pinned 4c485e3): `connectors.catalog` rows carry `logo_url` (the portal's
/// `logoUrl`). Connection card rows carry no logo yet; `logo_url`, `logoUrl` and an MCP `icons`
/// array (`{src, mimeType, sizes, theme}`, MCP 2025-11-25) are read wherever they appear, so a
/// gateway that adds them is drawn without a client change. A remote MCP server reached over
/// https falls back, last, to its own `/favicon.ico`.
public enum ConnectionIcons {
    /// The most inline image taken, in characters: about 192 KB decoded.
    static let maxInlineLength = 262_144
    static let maxAddressLength = 2048
    /// The most candidates a row keeps.
    static let maxCount = 6

    static let rasterTypes: Set<String> = ["image/png", "image/jpeg", "image/jpg", "image/gif", "image/webp"]

    /// Query names that look like they carry a credential. A logo behind one is not fetched.
    static let secretWords = ["token", "key", "secret", "password", "passwd", "auth", "credential", "signature", "sig", "session", "code", "jwt", "bearer"]

    /// `text` as a logo source, or nil: an https address that carries no credential, or a
    /// base64 raster image inline (`data:image/png;base64,…`; never SVG, which can carry script).
    public static func source(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.uppercased().contains("REDACTED") else { return nil }
        if text.lowercased().hasPrefix("data:") { return inline(text) }
        guard text.count <= maxAddressLength, let url = URL(string: text), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              !host.contains("*") else { return nil }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           items.contains(where: { looksSecret($0.name) }) { return nil }
        return url.absoluteString
    }

    static func looksSecret(_ name: String) -> Bool {
        let parts = name.lowercased().split(whereSeparator: { !$0.isLetter })
        // A short word must be the whole part (`key`, `sig`); a longer one anywhere in it (`access_token`, `apikey`).
        return parts.contains { part in part.hasSuffix("key") || secretWords.contains { part == $0 || ($0.count > 3 && part.contains($0)) } }
    }

    static func inline(_ text: String) -> String? {
        guard text.count <= maxInlineLength, let comma = text.firstIndex(of: ",") else { return nil }
        let header = text[text.index(text.startIndex, offsetBy: 5)..<comma].lowercased()
        let parts = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let type = parts.first, rasterTypes.contains(type), parts.last == "base64" else { return nil }
        let body = text[text.index(after: comma)...]
        guard let data = Data(base64Encoded: String(body), options: .ignoreUnknownCharacters), !data.isEmpty else { return nil }
        return text
    }

    /// The sources a row or catalog entry names, best first: its logo, then each MCP icon with
    /// raster before SVG (kept in the order given otherwise), without repeats.
    static func explicit(in row: JSONValue) -> [String] {
        var found: [String] = []
        for key in ["logo_url", "logoUrl", "icon_url", "iconUrl"] {
            if let text = row[key]?.stringValue { found.append(text) }
        }
        if case .array(let icons)? = row["icons"] {
            var raster: [String] = [], vector: [String] = []
            for icon in icons {
                guard let src = icon["src"]?.stringValue ?? icon.stringValue else { continue }
                let type = icon["mimeType"]?.stringValue?.lowercased() ?? ""
                let isVector = type.contains("svg") || src.lowercased().split(separator: "?").first?.hasSuffix(".svg") == true
                if isVector { vector.append(src) } else { raster.append(src) }
            }
            found += raster + vector
        }
        return unique(found.compactMap(source))
    }

    /// A remote MCP server's own `/favicon.ico`, at the origin it is reached at, when that is
    /// https to a named host that is not this machine. Only the origin is kept: never a path,
    /// query or account the launch line carried.
    public static func favicon(for launch: ConnectionTarget.Launch?) -> String? {
        guard let launch, launch.isRemote else { return nil }
        // Only the scheme and authority are read, so a scrubbed path or query never stands in the way.
        let target = launch.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard target.lowercased().hasPrefix("https://") else { return nil }
        let rest = target.dropFirst("https://".count)
        let authority = rest.prefix { !"/?#".contains($0) }
        guard !authority.uppercased().contains("REDACTED"), let url = URL(string: "https://" + authority),
              let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil,
              !["localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0"].contains(host), !host.hasSuffix(".localhost"),
              !host.contains("*") else { return nil }
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = url.host
        origin.port = url.port
        origin.path = "/favicon.ico"
        return origin.url?.absoluteString
    }

    static func unique(_ sources: [String]) -> [String] {
        var seen: Set<String> = []
        return Array(sources.filter { seen.insert($0).inserted }.prefix(maxCount))
    }

    /// A row's sources as a later snapshot leaves them: what the snapshot names, then what the
    /// earlier one named that it no longer repeats, then the favicon for where the server is now
    /// reached, so a logo once given is not lost to an update that leaves it out.
    static func merged(_ new: ConnectionTarget, keeping old: ConnectionTarget) -> [String] {
        let newFavicon = favicon(for: new.launch), oldFavicon = favicon(for: old.launch)
        let given = new.iconSources.filter { $0 != newFavicon } + old.iconSources.filter { $0 != oldFavicon && $0 != newFavicon }
        return unique(given + [newFavicon ?? oldFavicon].compactMap { $0 })
    }
}

/// One hosted app in the gateway's connector catalog (`connectors.catalog`), as the directory
/// card and the Connections screen list it.
public struct ConnectorCatalogEntry: Sendable, Equatable, Identifiable {
    public let slug: String
    public let name: String
    public let description: String
    public let category: String
    /// The logo to draw it with, best first (`ConnectionIcons`). Empty where none was given.
    public var iconSources: [String]
    public var id: String { slug }

    public init(slug: String, name: String, description: String = "", category: String = "", iconSources: [String] = []) {
        self.slug = slug
        self.name = name
        self.description = description
        self.category = category
        self.iconSources = iconSources
    }

    /// One catalog row, or nil without a slug. A row with no name is shown by its slug.
    public init?(row: JSONValue) {
        guard let slug = row["slug"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !slug.isEmpty else { return nil }
        let name = row["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(slug: slug, name: name.isEmpty ? slug : name, description: row["description"]?.stringValue ?? "",
                  category: row["category"]?.stringValue ?? "", iconSources: ConnectionIcons.explicit(in: row))
    }

    /// The catalog in a `connectors.catalog` result, each slug once, as first given.
    public static func catalog(from result: JSONValue) -> [ConnectorCatalogEntry] {
        guard case .array(let rows)? = result["connectors"] else { return [] }
        var seen: Set<String> = []
        return rows.compactMap(ConnectorCatalogEntry.init(row:)).filter { seen.insert($0.slug).inserted }
    }
}

extension ConnectionRequest {
    /// This card with each hosted app's row that names no logo given the catalog's, matched by
    /// slug. Rows that have their own are left as they are.
    public func withIcons(from catalog: [ConnectorCatalogEntry]) -> ConnectionRequest {
        let logos = Dictionary(catalog.map { ($0.slug, $0.iconSources) }, uniquingKeysWith: { first, _ in first })
        let targets = targets.map { target in
            guard target.kind == .connector, target.iconSources.isEmpty, let found = logos[target.name], !found.isEmpty else { return target }
            var target = target
            target.iconSources = found
            return target
        }
        return ConnectionRequest(opID: opID, seq: seq, deadline: deadline, targets: targets, suggested: suggested,
                                 settledBy: settledBy, isSettled: isSettled)
    }
}

extension GatewayClient {
    /// The hosted apps the gateway can connect (`connectors.catalog`), each with its logo where
    /// the catalog gives one. Throws `GatewayError.unsupported` on a gateway without the method,
    /// or `ConnectionRefusal` when it refuses (the catalog unavailable, signed out).
    public func connectorCatalog(profile: String) async throws -> [ConnectorCatalogEntry] {
        do {
            let result = try await requestWithReason("connectors.catalog", .object(["profile": .string(profile)]), timeout: .seconds(30))
            guard case .array? = result["connectors"] else { throw GatewayError.unexpectedReply(method: "connectors.catalog") }
            return ConnectorCatalogEntry.catalog(from: result)
        } catch let rejection as Rejection {
            throw ConnectionRefusal(code: rejection.code, reason: rejection.reason, message: rejection.message)
        }
    }
}
