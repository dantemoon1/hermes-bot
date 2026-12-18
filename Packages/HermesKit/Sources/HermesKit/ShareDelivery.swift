import Darwin
import Foundation
import UniformTypeIdentifiers

/// One share from a short-lived extension. The caller owns the draft and provides a
/// dedicated, disconnected client with the credentials for the selected gateway.
public enum ShareDelivery {
    public enum Result: Sendable, Equatable {
        case sent, unsent, uncertain
    }

    // The socket must hold both the base64 and JSON forms of each upload. Only read
    // one at a time, even when the person picked several files.
    public static let maxFiles = GroupFile.mostPerMessage
    public static let maxFileBytes = 4 * 1024 * 1024
    public static let maxTotalBytes = 16 * 1024 * 1024
    public static let maxTextBytes = 64 * 1024

    /// Neutralize Hermes workspace references in outside text before preview
    /// and recovery. Keep ordinary mentions and email addresses untouched.
    public static func literal(_ text: String) -> String {
        text.replacing(/(?:^|[^\w\/])@(?:(?:diff|staged)\b|[a-zA-Z][a-zA-Z0-9_-]*:\S)/) { match in
            String(match.output).replacingOccurrences(of: "@", with: "＠")
        }
    }

    /// Persist the possibility of delivery in `beforeSubmit`. If that fails the
    /// message stays unsent. Never retry a submission here, even for a group.
    public static func send(
        on client: GatewayClient, installID: String?, target: String, text: String, files: [URL],
        id: UUID, beforeSubmit: @Sendable () throws -> Void
    ) async -> Result {
        let result: Result
        do {
            result = try await deliver(on: client, installID: installID, target: target, text: text,
                                       files: files, id: id, beforeSubmit: beforeSubmit)
        } catch {
            // Only preparation and the caller's persistence step throw out of deliver.
            result = .unsent
        }
        await client.disconnect()
        return result
    }

    private static func deliver(
        on client: GatewayClient, installID: String?, target: String, text: String, files: [URL],
        id: UUID, beforeSubmit: @Sendable () throws -> Void
    ) async throws -> Result {
        try Task.checkCancellation()
        guard !target.isEmpty, files.count <= maxFiles, text.utf8.count <= maxTextBytes else { return .unsent }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty || !files.isEmpty else { return .unsent }
        // Hermes expands context references even in an ordinary prompt. An outside
        // app's text mustn't attach files or other context from the bot's workspace.
        guard literal(words) == words else { return .unsent }
        let uploads = try files.map(Upload.init)
        guard uploads.reduce(0, { $0 + $1.size }) <= maxTotalBytes else { return .unsent }

        await client.connect()
        let bots = try await client.listBots()
        guard await client.installID == installID else { return .unsent }
        if target.hasPrefix("group:") {
            let room = String(target.dropFirst("group:".count))
            guard !room.isEmpty else { return .unsent }
            let support = try await client.groupSupport()
            guard support.runsGroups, uploads.isEmpty || support.takesFiles,
                  try await client.groupState(room).group?.id == room else { return .unsent }
            let eventID = id.uuidString.lowercased()
            var attachments: [GroupFile] = []
            for (index, upload) in uploads.enumerated() {
                let file = try await client.uploadToGroup(room, uploadID: "\(eventID)-\(index)", name: upload.name,
                                                         mime: upload.mime, data: upload.read())
                attachments.append(file)
            }
            try Task.checkCancellation()
            try beforeSubmit()
            do {
                try await client.say(words, with: attachments, inGroup: room, eventID: eventID)
                return .sent
            } catch is GatewayClient.GroupNotSaid {
                return .unsent
            } catch GatewayError.unsupported {
                return .unsent
            } catch {
                // Even a refusal can mean a forwarding gateway lost the owner's answer.
                return .uncertain
            }
        }

        guard let bot = bots.first(where: { $0.id == target }) else { return .unsent }
        let authority = await client.sessionAuthorityOnceGreeted()
        // Legacy image uploads wait for *any* next prompt in this live session. The
        // extension can disappear at any point, so never put a picture in that queue.
        for upload in uploads where upload.isPicture {
            guard authority, ["png", "jpg", "jpeg", "gif", "webp"].contains(upload.ending) else { return .unsent }
        }
        let chat = try await open(bot, on: client, installID: installID)
        var references: [String] = []
        var pictures: [StagedPicture] = []
        for upload in uploads {
            if upload.isPicture {
                let picture = try await client.attachImage(upload.read(), named: upload.name, in: chat, profile: target)
                guard case .staged(let held) = picture else { return .unsent }
                pictures.append(held)
            } else {
                let file = try await client.attachFile(upload.read(), named: upload.name, type: upload.mime, in: chat, profile: target)
                guard case .file(let reference, _) = file else { return .unsent }
                references.append(reference)
            }
        }
        var message = ([words] + references).filter { !$0.isEmpty }.joined(separator: " ")
        if message.isEmpty {
            message = pictures.map { "[User attached image: \($0.name)]" }.joined(separator: "\n")
        }
        if !authority {
            // A previous sender could have left a picture. Count without taking
            // anything away from another composer or closing its live session.
            do {
                guard try await client.detachImage(at: GatewayClient.noPicture, in: chat, profile: target) == 0 else { return .unsent }
            } catch GatewayError.unsupported {
                // As in ChatModel.takeBack, a gateway without the method has
                // no known queue. A missing count or a transport error still fails.
            }
        }
        try Task.checkCancellation()
        try beforeSubmit()
        do {
            // Always a prompt, including when shared text begins with a slash.
            try await client.send(message, in: chat, profile: target, pictures: pictures)
            return .sent
        } catch GatewayError.rejected(4090, let message) {
            // The owner may have queued it despite this refusal.
            return message.localizedCaseInsensitiveContains("nothing was sent") ? .unsent : .uncertain
        } catch GatewayError.rejected, GatewayError.unsupported, GatewayError.notConnected {
            return .unsent
        } catch {
            return .uncertain
        }
    }

    private static func open(_ bot: Bot, on client: GatewayClient, installID: String?) async throws -> LiveChat {
        if let chat = bot.chat { return try await client.openChat(chat, profile: bot.id) }
        do {
            return try await client.startChat(profile: bot.id)
        } catch GatewayError.rejected {
            // Another device may have created the permanent chat since profiles.list.
            let bots = try await client.listBots()
            guard await client.installID == installID, let chat = bots.first(where: { $0.id == bot.id })?.chat else {
                throw GatewayError.unexpectedReply(method: "profiles.list")
            }
            return try await client.openChat(chat, profile: bot.id)
        }
    }

    /// Check every local file before uploading any. Keep each descriptor so a
    /// replacement at the same path cannot change what goes to the gateway.
    private struct Upload {
        let handle: FileHandle
        let size: Int
        let name: String
        let ending: String
        let mime: String
        let isPicture: Bool

        init(_ url: URL) throws {
            guard url.isFileURL, !url.lastPathComponent.isEmpty,
                  url.lastPathComponent.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= maxFileBytes else { throw CocoaError(.fileReadCorruptFile) }
            size = Int(info.st_size)
            name = url.lastPathComponent
            ending = url.pathExtension.lowercased()
            let type = UTType(filenameExtension: ending)
            mime = type?.preferredMIMEType ?? "application/octet-stream"
            isPicture = GatewayClient.pictureEndings.contains(ending) || type?.conforms(to: .image) == true
        }

        func read() throws -> Data {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: size + 1), data.count == size else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return data
        }
    }
}
