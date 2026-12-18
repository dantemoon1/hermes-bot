import CryptoKit
import Foundation

public enum WalletKind: String, Codable, Sendable, CaseIterable {
    case card, address
}

public struct WalletItem: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let kind: WalletKind
    public let label: String
    public let summary: String
    public let isDefault: Bool
    /// A stable per-item hash. Unrelated wallet edits leave it unchanged.
    public let version: String

    public init(id: String, kind: WalletKind, label: String, summary: String, isDefault: Bool,
                version: String = "") {
        self.id = id
        self.kind = kind
        self.label = label
        self.summary = summary
        self.isDefault = isDefault
        self.version = version
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, label, summary, isDefault, version
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        kind = try values.decode(WalletKind.self, forKey: .kind)
        label = try values.decode(String.self, forKey: .label)
        summary = try values.decode(String.self, forKey: .summary)
        isDefault = try values.decode(Bool.self, forKey: .isDefault)
        version = try values.decodeIfPresent(String.self, forKey: .version) ?? ""
    }
}

/// Only a saved address can be read back, and only over the sealed channel.
public struct WalletAddressDetail: Codable, Sendable, Equatable {
    public let id: String
    public let kind: WalletKind
    public let label: String
    public let version: String
    public let fields: [String: String]

    public init(id: String, kind: WalletKind, label: String, version: String, fields: [String: String]) {
        self.id = id
        self.kind = kind
        self.label = label
        self.version = version
        self.fields = fields
    }
}

/// Only references and display summaries come back from Hermes.
public struct WalletSnapshot: Codable, Sendable, Equatable {
    public let revision: String
    public let items: [WalletItem]

    public init(revision: String, items: [WalletItem]) {
        self.revision = revision
        self.items = items
    }
}

public enum WalletError: Error, Sendable, Equatable {
    case unavailable, stale, invalid
}

public struct WalletRequest: Encodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let op: String
    private let revision: String?
    private let id: String?
    private let kind: WalletKind?
    private let label: String?
    private let makeDefault: Bool?
    private let fields: [String: String]?

    public init(op: String, revision: String? = nil, id: String? = nil, kind: WalletKind? = nil,
                label: String? = nil, makeDefault: Bool? = nil, fields: [String: String]? = nil) {
        self.op = op
        self.revision = revision
        self.id = id
        self.kind = kind
        self.label = label
        self.makeDefault = makeDefault
        self.fields = fields
    }

    public var description: String { "WalletRequest(hidden)" }
    public var debugDescription: String { description }

    /// Leave full field validation to Hermes; enforce strict allowed keys and optional 3–4 digit CVC shape locally.
    fileprivate var valid: Bool {
        if op == "list" {
            return revision == nil && id == nil && kind == nil && fields == nil && label == nil && makeDefault == nil
        }
        if op == "get" {
            return id?.isEmpty == false && revision == nil && kind == nil && label == nil
                && fields == nil && makeDefault == nil
        }
        guard revision?.isEmpty == false, id?.isEmpty != true else { return false }
        if op == "default" || op == "remove" {
            return id != nil && fields == nil && label == nil && makeDefault == nil
        }
        guard op == "save", let kind, label?.isEmpty == false else { return false }
        guard let fields else { return id != nil } // A rename keeps the existing fields in Hermes.
        let allowed: Set<String> = switch kind {
        case .card: ["number", "expiry", "name", "postal", "brand", "cvc"]
        case .address: ["recipient", "line1", "line2", "city", "region", "postal", "country", "email", "phone"]
        }
        guard allowed.isSuperset(of: fields.keys) else { return false }
        if kind == .card, let cvc = fields["cvc"], !cvc.isEmpty {
            return (3...4).contains(cvc.count)
                && cvc.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.decimalDigits.contains($0) }
        }
        return true
    }
}

extension GatewayClient {
    /// The advertised key is authenticated by this connection. A fresh client key
    /// binds each response to just one invocation, including two simultaneous reads.
    public func wallet(_ request: WalletRequest, profile: String) async throws -> WalletSnapshot {
        let plaintext = try await sealedWallet(request, profile: profile)
        do {
            try Self.throwWalletFailure(plaintext)
            let result = try JSONDecoder().decode(WalletSnapshot.self, from: plaintext)
            guard !result.revision.isEmpty, !result.items.contains(where: { $0.id.isEmpty }),
                  Set(result.items.map(\.id)).count == result.items.count else { throw WalletError.unavailable }
            return result
        } catch let error as WalletError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Never surface an RPC message or a decoder error containing submitted data.
            throw WalletError.unavailable
        }
    }

    /// Read one saved address back. Cards are out of scope and refused by Hermes.
    public func walletAddressDetail(id: String, profile: String) async throws -> WalletAddressDetail {
        let plaintext = try await sealedWallet(.init(op: "get", id: id), profile: profile)
        do {
            try Self.throwWalletFailure(plaintext)
            let result = try JSONDecoder().decode(WalletAddressDetail.self, from: plaintext)
            guard result.id == id, !result.id.isEmpty, result.kind == .address else { throw WalletError.unavailable }
            return result
        } catch let error as WalletError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WalletError.unavailable
        }
    }

    /// One X25519 + AES-GCM exchange, pinned to the installation and account of this socket.
    private func sealedWallet(_ request: WalletRequest, profile: String) async throws -> Data {
        guard request.valid, profile.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) != nil else {
            throw WalletError.invalid
        }
        let generation = sockets
        let method = "plugin.hermie-device.wallet"
        do {
            guard await sessionAuthorityOnceGreeted() else { throw WalletError.unavailable }
            let identity = try await walletIdentity(on: generation, profile: profile)
            let hello = try await self.request(method, .object([
                "profile": .string(profile), "action": .string("hello")
            ]))
            guard hello["version"] == .number(1), let encoded = hello["key"]?.stringValue,
                  let bytes = Data(base64Encoded: encoded), bytes.count == 32 else { throw WalletError.unavailable }
            let server = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: bytes)
            let client = Curve25519.KeyAgreement.PrivateKey()
            let shared = try client.sharedSecretFromKeyAgreement(with: server)
            let key = shared.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: Data(), sharedInfo: Data("hermie-wallet-v1:\(profile)".utf8),
                outputByteCount: 32)
            let sealed = try AES.GCM.seal(JSONEncoder().encode(request), using: key, authenticating: Data("request".utf8))
            guard let box = sealed.combined, try await walletIdentity(on: generation, profile: profile) == identity
            else { throw WalletError.unavailable }
            let response = try await self.request(method, .object([
                "profile": .string(profile), "action": .string("box"),
                "client": .string(client.publicKey.rawRepresentation.base64EncodedString()),
                "box": .string(box.base64EncodedString())
            ]))
            guard let reply = response["box"]?.stringValue, let data = Data(base64Encoded: reply),
                  try await walletIdentity(on: generation, profile: profile) == identity
            else { throw WalletError.unavailable }
            return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key,
                                    authenticating: Data("response".utf8))
        } catch let error as WalletError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Never surface an RPC message or a decoder error containing submitted data.
            throw WalletError.unavailable
        }
    }

    private static func throwWalletFailure(_ plaintext: Data) throws {
        guard let failure = try? JSONDecoder().decode(WalletFailure.self, from: plaintext) else { return }
        switch failure.error {
        case "invalid": throw WalletError.invalid
        case "stale": throw WalletError.stale
        default: throw WalletError.unavailable
        }
    }

    private struct WalletFailure: Decodable {
        let error: String
    }
}
