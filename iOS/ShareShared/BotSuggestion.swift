import HermesBotUI
import Intents
import SwiftUI
import os

/// A generic launch may use the last recipient. A suggestion must match a
/// current conversation, even if its old profile name has since been reused.
enum ShareLaunch: Equatable {
    case ordinary
    case suggestion(UUID?)

    init(intent: INIntent?) {
        guard let intent else { self = .ordinary; return }
        self = .suggestion((intent as? INSendMessageIntent)?.conversationIdentifier.flatMap(UUID.init(uuidString:)))
    }

    func initialRecipient(in directory: ShareDirectory, recent: ShareRecipient?) -> ShareRecipient? {
        switch self {
        case .ordinary: return recent
        case .suggestion(let id):
            guard let id else { return nil }
            return directory.recipients.first { !$0.isGroup && directory.conversations?[$0.id] == id }
        }
    }
}

/// Only the local conversation UUID, display name and face go to iOS.
/// Never pass a prompt, file, URL, server address or account identifier.
@MainActor
enum BotSuggestion {
    static func portrait(_ bot: ShareRecipient) -> UIImage? {
        let renderer = ImageRenderer(content:
            BotAvatar(bot.faces.first ?? .main, size: 92)
                .frame(width: 120, height: 120)
                .background(Color(white: 0.95))
                .environment(\.colorScheme, .light))
        renderer.scale = 3
        return renderer.uiImage
    }

    static func interaction(for bot: ShareRecipient, in directory: ShareDirectory) -> INInteraction? {
        guard !bot.isGroup, directory.recipients.contains(bot),
              let id = directory.conversations?[bot.id]?.uuidString else { return nil }
        let image = portrait(bot)?.pngData().map { INImage(imageData: $0) }
        let person = INPerson(personHandle: INPersonHandle(value: id, type: .unknown),
                              nameComponents: nil, displayName: bot.name, image: image,
                              contactIdentifier: nil, customIdentifier: id)
        let intent = INSendMessageIntent(recipients: [person], outgoingMessageType: .outgoingMessageText,
                                         content: nil, speakableGroupName: nil, conversationIdentifier: id,
                                         serviceName: nil, sender: nil, attachments: nil)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = id
        return interaction
    }

    /// Best effort after acknowledgement. A SiriKit failure cannot change the
    /// outcome of a message or cause it to be submitted again.
    static func sent(to id: String, in directory: ShareDirectory) async {
        guard let recipient = directory.recipients.first(where: { $0.id == id }),
              let token = directory.conversations?[id],
              let box = ShareBox.shared, box.directory?.conversations?[id] == token,
              let activity = interaction(for: recipient, in: directory) else { return }
        let log = Logger(subsystem: "Hermie", category: "ShareSuggestions")
        do {
            try await activity.donate()
            log.debug("iOS accepted a bot interaction.")
        } catch {
            log.debug("Bot interaction unavailable (code \((error as NSError).code, privacy: .public)).")
            return
        }
        // A deletion or sign-out can overtake the asynchronous donation.
        if let current = box.directory, current.conversations?[id] == token { return }
        try? await INInteraction.delete(with: token.uuidString)
    }

    static func retire(_ previous: ShareDirectory?, keeping current: ShareDirectory? = nil) {
        guard let old = previous?.conversations else { return }
        for (id, token) in old where current?.conversations?[id] != token {
            INInteraction.delete(with: token.uuidString, completion: nil)
        }
    }
}
