import Foundation
import Network

/// What the Mac shows as a QR code for an iPhone to scan: where the gateway is and, for a
/// gateway that takes a token, the token. A gateway signed in to with a username and
/// password gives the address and the username; the password is typed on the phone, since
/// the Mac keeps none and a refresh token cannot be shared.
///
/// It is read only by the app's own scanner. No link opens the app with one, so a secret
/// never arrives from outside.
public struct PairingCode: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Way: Sendable, Equatable {
        case token(String)
        case password(username: String)
    }

    /// The gateway's address in full, with how it is reached.
    public let address: String
    public let way: Way
    /// The person's own name for the gateway, to carry over.
    public let name: String?

    public init(address: String, way: Way, name: String? = nil) {
        self.address = address
        self.way = way
        self.name = name?.isEmpty == true ? nil : name
    }

    private static let scheme = "hermesbot"
    private static let path = "pair"

    /// What the QR code holds.
    public var text: String {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.path = Self.path
        var items = [URLQueryItem(name: "v", value: "1"), URLQueryItem(name: "a", value: address)]
        switch way {
        case .token(let token): items.append(URLQueryItem(name: "t", value: token))
        case .password(let username): items.append(URLQueryItem(name: "u", value: username))
        }
        if let name { items.append(URLQueryItem(name: "n", value: name)) }
        components.queryItems = items
        return components.string ?? ""
    }

    /// Reads a scanned code. Nil for anything that is not one of ours, or names an address
    /// that is not an http or https one.
    public init?(text: String) {
        guard text.utf8.count <= 4096, let components = URLComponents(string: text),
              components.scheme == Self.scheme, components.path == Self.path else { return nil }
        var values: [String: String] = [:]
        for item in components.queryItems ?? [] where values[item.name] == nil { values[item.name] = item.value ?? "" }
        guard values["v"] == "1", let address = values["a"], let url = URL(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host()?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        if let token = values["t"], !token.isEmpty {
            self.init(address: address, way: .token(token), name: values["n"])
        } else if let username = values["u"], !username.isEmpty {
            self.init(address: address, way: .password(username: username), name: values["n"])
        } else {
            return nil
        }
    }

    /// The address is one only the computer it is on can use, so a phone cannot reach it.
    public var isLoopbackOnly: Bool { Self.isLoopback(address) }

    public static func isLoopback(_ address: String) -> Bool {
        guard let host = URL(string: address)?.host()?.lowercased() else { return false }
        // However it is spelled: "localhost." and "[0:0:0:0:0:0:0:1]" lead there too.
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if let address = IPv6Address(bare) { return address == .any || address.isLoopback || address.asIPv4?.isLoopback == true }
        return bare == "0.0.0.0" || bare == "localhost" || bare.hasSuffix(".localhost") || bare == "::1" || bare.hasPrefix("127.")
    }

    public var description: String { "PairingCode(\(address), secret: hidden)" }
    public var debugDescription: String { description }
}
