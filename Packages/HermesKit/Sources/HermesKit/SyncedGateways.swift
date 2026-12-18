import Foundation
import Security

/// A gateway kept in the person's iCloud Keychain, so that a device they have not used yet
/// connects to it with nothing asked.
public struct SyncedGateway: Sendable, Equatable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Way: Sendable, Equatable {
        case token
        case password(username: String)
    }

    /// In full, as it is saved on the device that connected to it.
    public let address: String
    /// The person's own name for it.
    public var name: String?
    public var way: Way
    /// Which Hermes it is, where it says: another one at the same address, as on someone
    /// else's network, is not it.
    public var installID: String?
    /// When a device last came to use it, which puts the latest first.
    public var usedAt: Date
    /// The token, or the password. Nil where it is not known: one signed in to before
    /// passwords were kept, or one whose secret has yet to reach this device.
    public var secret: String?

    public init(address: String, name: String? = nil, way: Way, installID: String? = nil, usedAt: Date = Date(), secret: String? = nil) {
        self.address = address
        self.name = name
        self.way = way
        self.installID = installID
        self.usedAt = usedAt
        self.secret = secret
    }

    public var id: String { address }
    /// What it is called wherever it is offered.
    public var label: String { name ?? GatewayEndpoint(address)?.label ?? address }

    // The secret must not reach a log or a failed test's output by way of a print.
    public var description: String { "SyncedGateway(\(address), \(secret == nil ? "no secret" : "secret: hidden"))" }
    public var debugDescription: String { description }
}

/// Where the items that follow the person between devices are kept.
public protocol SyncedItems: Sendable {
    func all(_ kind: SyncedItemKind) throws -> [String: Data]
    func write(_ data: Data, as account: String, _ kind: SyncedItemKind) throws
    func remove(_ account: String, _ kind: SyncedItemKind) throws
}

/// A gateway is two items under its address. iCloud keeps the later of two devices' changes
/// to an item and drops the other whole, so what opens a gateway is an item of its own:
/// naming the gateway on one device can never put back a password changed on another.
public enum SyncedItemKind: String, Sendable, CaseIterable {
    case details = "Hermes Bot gateway"
    case secret = "Hermes Bot gateway secret"
}

/// The gateways the person's devices have connected to, in their iCloud Keychain.
public struct SyncedGatewayStore: Sendable {
    private let items: any SyncedItems
    private let takesLoopback: Bool

    /// `takesLoopback` is for tests, whose gateway is on this very computer.
    public init(_ items: any SyncedItems, takesLoopback: Bool = false) {
        self.items = items
        self.takesLoopback = takesLoopback
    }

    /// For the app that is running: nil where its copy may not use iCloud Keychain. Nor is it
    /// used with `HERMES_BOT_STORE`, which is for trying setup without the real gateways.
    public static func forApp() -> SyncedGatewayStore? {
        #if DEBUG
        // Tests that run in the app never reach the Keychain by it.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
        // For trying first run where nothing syncs: a list of gateways held in memory only.
        let arguments = ProcessInfo.processInfo.arguments
        if let at = arguments.firstIndex(of: "-syncedGateways"), at + 1 < arguments.count { return pretend(arguments[at + 1]) }
        #endif
        #if DEBUG || os(macOS)
        guard (ProcessInfo.processInfo.environment["HERMES_BOT_STORE"] ?? "").isEmpty else { return nil }
        #endif
        return SyncedKeychain.forApp().map { SyncedGatewayStore($0) }
    }

    /// Whether a gateway can be kept: not one that only the computer it is on can reach.
    public func takes(_ address: String) -> Bool {
        GatewayEndpoint(address) != nil && (takesLoopback || !PairingCode.isLoopback(address))
    }

    private struct Details: Codable {
        var name: String?
        /// No longer read. Still written, as false: builds from before 0.6 need the key.
        var plainHTTPChosen: Bool? = false
        /// Nil for a gateway that takes a token.
        var username: String?
        var installID: String?
        var usedAt: Date
    }

    /// Names the way it opens the gateway, whatever the details have come to say: a token is
    /// never sent as a password.
    private struct Secret: Codable {
        var username: String?
        var secret: String
    }

    /// Every gateway, the last one used first. Empty where the Keychain cannot say.
    public func all() -> [SyncedGateway] {
        guard let details = try? items.all(.details) else { return [] }
        let secrets = (try? items.all(.secret)) ?? [:]
        return details.compactMap { address, data -> SyncedGateway? in
            guard takes(address), let details = try? JSONDecoder().decode(Details.self, from: data) else { return nil }
            let secret = secrets[address].flatMap { try? JSONDecoder().decode(Secret.self, from: $0) }.flatMap { $0.secret.isEmpty ? nil : $0 }
            let username = secret.map(\.username) ?? details.username
            return SyncedGateway(
                address: address, name: details.name.flatMap { $0.isEmpty ? nil : $0 },
                way: username.map { .password(username: $0) } ?? .token, installID: details.installID, usedAt: details.usedAt, secret: secret?.secret)
        }
        .sorted { ($0.usedAt, $1.address) > ($1.usedAt, $0.address) }
    }

    /// Keeps a gateway and, where it is known, what opens it.
    public func keep(_ gateway: SyncedGateway) throws {
        guard takes(gateway.address) else { return }
        let username: String? = if case .password(let name) = gateway.way { name } else { nil }
        let encoder = JSONEncoder()
        // The secret first: whoever sees the gateway arrive then has what opens it too.
        if let secret = gateway.secret {
            try items.write(encoder.encode(Secret(username: username, secret: secret)), as: gateway.address, .secret)
        }
        try items.write(
            encoder.encode(Details(name: gateway.name, username: username, installID: gateway.installID, usedAt: gateway.usedAt)),
            as: gateway.address, .details)
    }

    /// Takes a gateway out of iCloud, for every device.
    public func remove(_ address: String) throws {
        for kind in SyncedItemKind.allCases { try items.remove(address, kind) }
    }
}

/// The items in memory only: for tests, and for trying first run in development.
public final class SyncedItemsInMemory: SyncedItems, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SyncedItemKind: [String: Data]] = [:]

    public init() {}

    public func all(_ kind: SyncedItemKind) -> [String: Data] { lock.withLock { items[kind] ?? [:] } }
    public func write(_ data: Data, as account: String, _ kind: SyncedItemKind) { lock.withLock { items[kind, default: [:]][account] = data } }
    public func remove(_ account: String, _ kind: SyncedItemKind) { lock.withLock { items[kind]?[account] = nil } }
}

#if DEBUG
extension SyncedGatewayStore {
    /// `-syncedGateways '[{"address": …, "name": …, "token": …}, {"address": …, "username": …, "password": …}]'`
    /// at launch, the last one used first.
    static func pretend(_ text: String) -> SyncedGatewayStore? {
        guard let listed = try? JSONDecoder().decode([[String: String]].self, from: Data(text.utf8)) else { return nil }
        let store = SyncedGatewayStore(SyncedItemsInMemory(), takesLoopback: true)
        for (place, one) in listed.enumerated() {
            guard let address = one["address"] else { continue }
            try? store.keep(SyncedGateway(
                address: address, name: one["name"], way: one["username"].map { .password(username: $0) } ?? .token,
                usedAt: Date(timeIntervalSince1970: -Double(place)), secret: one["token"] ?? one["password"]))
        }
        return store
    }
}
#endif

/// The items in the Keychain, in a group the Mac and iPhone apps share, each marked to be
/// kept by iCloud Keychain on every device of the person's. Where iCloud Keychain is off
/// they stay on this device, and go up should it be turned on.
public struct SyncedKeychain: SyncedItems {
    private let group: String

    /// Nil where this copy of the app may not use the group: one run by hand or signed for
    /// this Mac only, which has no provisioning profile to say it may.
    public init?(group: String?) {
        guard let group, !group.isEmpty else { return nil }
        self.group = group
        // Asked for by name: without the group in the question the Keychain says only that
        // there is nothing there.
        let status = SecItemCopyMatching(item(nil, .details) as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecItemNotFound else { return nil }
    }

    /// For the app that is running: the group its bundle names.
    public static func forApp() -> SyncedKeychain? {
        SyncedKeychain(group: Bundle.main.object(forInfoDictionaryKey: "GatewayKeychainGroup") as? String)
    }

    private func item(_ account: String?, _ kind: SyncedItemKind) -> [CFString: Any] {
        var item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: kind.rawValue,
            kSecAttrAccessGroup: group, kSecAttrSynchronizable: true, kSecUseDataProtectionKeychain: true,
        ]
        if let account { item[kSecAttrAccount] = account }
        return item
    }

    public func all(_ kind: SyncedItemKind) throws -> [String: Data] {
        var query = item(nil, kind)
        query[kSecReturnAttributes] = true
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let rows = found as? [[CFString: Any]] else { throw GatewayStore.Failure.keychain(status) }
        var items: [String: Data] = [:]
        for row in rows {
            guard let account = row[kSecAttrAccount] as? String, let data = row[kSecValueData] as? Data else { continue }
            if let accessible = row[kSecAttrAccessible] as? String,
               accessible != (kSecAttrAccessibleAfterFirstUnlock as String) {
                _ = SecItemUpdate(
                    item(account, kind) as CFDictionary,
                    [kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock] as CFDictionary
                )
            }
            items[account] = data
        }
        return items
    }

    public func write(_ data: Data, as account: String, _ kind: SyncedItemKind) throws {
        let new: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrLabel: kind.rawValue,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(item(account, kind) as CFDictionary, new as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item(account, kind).merging(new) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GatewayStore.Failure.keychain(status) }
    }

    public func remove(_ account: String, _ kind: SyncedItemKind) throws {
        let status = SecItemDelete(item(account, kind) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GatewayStore.Failure.keychain(status) }
    }
}

extension SyncedKeychain: SyncedPreferenceStore {
    private static let preferenceService = "Hermes Bot preferences"

    /// Returns the synced Keychain store for preferences only outside tests, fixtures, and `HERMES_BOT_STORE`.
    public static func forPreferences() -> SyncedKeychain? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
        #endif
        #if DEBUG || os(macOS)
        guard (ProcessInfo.processInfo.environment["HERMES_BOT_STORE"] ?? "").isEmpty else { return nil }
        #endif
        if Telemetry.isFixtureEnvironment() { return nil }
        return SyncedKeychain.forApp()
    }

    private func preferenceItem(_ key: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.preferenceService,
            kSecAttrAccount: key,
            kSecAttrAccessGroup: group,
            kSecAttrSynchronizable: true,
            kSecUseDataProtectionKeychain: true,
        ]
    }

    public func readPreference(key: String) throws -> Data? {
        var query = preferenceItem(key)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw GatewayStore.Failure.keychain(status) }
        return found as? Data
    }

    public func writePreference(_ data: Data, key: String) throws {
        let new: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrLabel: Self.preferenceService,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(preferenceItem(key) as CFDictionary, new as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(preferenceItem(key).merging(new) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GatewayStore.Failure.keychain(status) }
    }
}
