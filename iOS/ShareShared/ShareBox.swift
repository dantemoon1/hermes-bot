import Foundation
import HermesBotUI
import HermesKit
import Security

struct ShareRecipient: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let faces: [AvatarLook]
    var takesFiles = true
    var isGroup: Bool { id.hasPrefix("group:") }
    var target: PushTarget { isGroup ? .group(String(id.dropFirst(6))) : .bot(id) }
}

struct ShareDirectory: Codable, Equatable, Sendable {
    let scope: UUID
    let recipients: [ShareRecipient]
    let picturePending: Bool
    // Older directories have no tokens. Only the app creates them, and only
    // while the same bot stays in the roster of the same account.
    var conversations: [String: UUID]?
}

/// Only the app and the share extension can open this container. File providers'
/// temporary URLs are never kept. The only cross-process credential is in Keychain.
struct ShareBox: Sendable {
    static var shared: Self? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "ShareKeychainGroup") as? String,
              let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: "group.com.dantemoon1.hermes-bot.ios.share") else { return nil }
        return Self(root: container.appending(path: "Shares"), keychainGroup: group)
    }

    let root: URL
    let keychainGroup: String
    var keychainAccount = "active"
    private var index: URL { root.appending(path: "Recipients.json") }
    var directory: ShareDirectory? { read(ShareDirectory.self, at: index) }

    private struct Account: Codable {
        let scope: UUID
        let access: GatewayClient.ShareAccess
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Hermie Share",
         kSecAttrAccount as String: keychainAccount, kSecAttrAccessGroup as String: keychainGroup]
    }

    private func account() throws -> Account? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw CocoaError(.fileReadNoPermission) }
        return try JSONDecoder().decode(Account.self, from: data)
    }

    func forget() {
        try? FileManager.default.removeItem(at: root)
        SecItemDelete(query as CFDictionary)
    }

    @discardableResult
    func publish(_ access: GatewayClient.ShareAccess, recipients: [ShareRecipient], picturePending: Bool,
                 pendingDeletion: Set<String> = []) throws -> ShareDirectory {
        let previous = try account()
        let scope = previous.flatMap { $0.access.sameAccount(as: access) ? $0.scope : nil } ?? UUID()
        try Self.prepare(root)
        let value = try JSONEncoder().encode(Account(scope: scope, access: access))
        let update: [String: Any] = [kSecValueData as String: value,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(update) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
        let old = directory
        let retained = old?.scope == scope ? old?.conversations : nil
        // A pending deletion hides the bot as a destination. Keep its identity
        // until the gateway actually removes it, in case the delete fails.
        var conversations = retained?.filter { pendingDeletion.contains($0.key) } ?? [:]
        for bot in recipients where !bot.isGroup {
            conversations[bot.id] = retained?[bot.id] ?? UUID()
        }
        let list = ShareDirectory(scope: scope, recipients: recipients, picturePending: picturePending,
                                  conversations: conversations)
        if old != list { try write(list, to: index) }
        // On failure neither store is trusted on its own. Retire the previous
        // drafts only after the replacement has committed in both stores.
        if let old, old.scope != scope {
            for draft in pending(in: old.scope) { try? remove(draft) }
            try? FileManager.default.removeItem(at: root.appending(path: old.scope.uuidString + ".last"))
        }
        return list
    }

    static func prepare(_ url: URL) throws {
        var url = url
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func write<T: Encodable>(_ item: T, to url: URL) throws {
        try JSONEncoder().encode(item).write(to: url, options: [.atomic, .completeFileProtection])
    }

    private func read<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func recent(in list: ShareDirectory) -> ShareRecipient? {
        let key = read(String.self, at: root.appending(path: list.scope.uuidString + ".last"))
        return list.recipients.first { $0.id == key } ?? list.recipients.first
    }

    struct Draft: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let scope: UUID
        let recipient: ShareRecipient
        let text: String
        let names: [String]
        let date: Date
        var uncertain = false
    }

    private func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }
    private func manifest(_ id: UUID) -> URL { folder(id).appending(path: "draft.json") }
    func files(_ draft: Draft) -> [URL] {
        draft.names.enumerated().map { folder(draft.id).appending(path: String($0.offset)).appending(component: $0.element) }
    }

    func remove(_ draft: Draft) throws {
        try FileManager.default.removeItem(at: folder(draft.id))
    }

    /// The system can terminate a share process without any cleanup callback. A
    /// kernel lock goes away with that process, even in the middle of a submit.
    private func lock(_ id: UUID) throws -> FileHandle {
        let fd = open(folder(id).appending(path: "lock").path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func pending(in scope: UUID) -> [Draft] {
        let children = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return children.compactMap { name -> Draft? in
            guard let id = UUID(uuidString: name), let handle = try? lock(id) else { return nil }
            defer { try? handle.close() }
            guard let draft = read(Draft.self, at: manifest(id)), draft.id == id, draft.scope == scope else { return nil }
            return draft
        }.sorted { $0.date < $1.date }
    }

    func save(_ draft: Draft, urls: [URL]) throws {
        guard draft.names.count == urls.count else { throw CocoaError(.fileWriteUnknown) }
        for (source, destination) in zip(urls, files(draft)) {
            try Self.prepare(destination.deletingLastPathComponent())
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
        }
        try write(draft, to: manifest(draft.id))
    }

    /// Hold the same cross-process lock during review as during extension delivery.
    /// A relaunch before Send sees the original draft, including the files.
    func reserve(_ draft: Draft) throws -> FileHandle {
        let lease = try lock(draft.id)
        guard try account()?.scope == draft.scope,
              read(Draft.self, at: manifest(draft.id)) == draft else { throw CocoaError(.userCancelled) }
        return lease
    }

    func finishReview(_ draft: Draft, accepted: Bool) {
        if accepted {
            try? remove(draft)
        } else if directory?.scope == draft.scope {
            try? write(draft, to: manifest(draft.id))
        }
    }

    func markSubmitting(_ draft: Draft, inApp: Bool = false, conversation: UUID? = nil) throws {
        guard try account()?.scope == draft.scope, let current = directory, current.scope == draft.scope,
              let recipient = current.recipients.first(where: { $0.id == draft.recipient.id }),
              conversation == nil || current.conversations?[recipient.id] == conversation,
              draft.names.isEmpty || recipient.takesFiles,
              inApp || !current.picturePending || draft.recipient.isGroup else { throw CocoaError(.userCancelled) }
        var uncertain = draft
        uncertain.uncertain = true
        try write(uncertain, to: manifest(draft.id))
    }

    func deliver(to recipient: ShareRecipient, scope: UUID, text: String, urls: [URL], conversation: UUID? = nil) async throws -> ShareDelivery.Result {
        guard let list = directory, list.scope == scope, let account = try account(), account.scope == scope,
              let recipient = list.recipients.first(where: { $0.id == recipient.id }),
              conversation == nil || list.conversations?[recipient.id] == conversation,
              urls.isEmpty || recipient.takesFiles else {
            throw CocoaError(.userCancelled)
        }
        let draft = Draft(id: UUID(), scope: scope, recipient: recipient, text: text,
                          names: urls.map(\.lastPathComponent), date: .now)
        try Self.prepare(folder(draft.id))
        let handle = try lock(draft.id)
        defer { try? handle.close() }
        do { try save(draft, urls: urls) } catch {
            try? remove(draft)
            throw error
        }
        guard let current = directory else { return .unsent }
        guard current.scope == scope else {
            try? remove(draft)
            throw CocoaError(.userCancelled)
        }
        guard !list.picturePending || recipient.isGroup,
              let client = try? await account.access.client() else { return .unsent }
        let result = await ShareDelivery.send(on: client, installID: account.access.installID, target: recipient.id,
                                              text: text, files: files(draft), id: draft.id) {
            try markSubmitting(draft, conversation: conversation)
        }
        if result != .sent, let current = directory, current.scope != scope {
            try? remove(draft)
            throw CocoaError(.userCancelled)
        }
        switch result {
        case .sent:
            try? remove(draft)
            try? write(recipient.id, to: root.appending(path: scope.uuidString + ".last"))
        case .unsent:
            try? write(draft, to: manifest(draft.id))
        case .uncertain: break
        }
        return result
    }
}
