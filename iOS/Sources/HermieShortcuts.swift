import AppIntents
import Foundation

/// Shortcut IDs include the gateway's random local scope. A saved shortcut
/// must never silently switch to a different bot after account changes.
struct HermieRecipient: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Bot or group")
    static let defaultQuery = Recipients()
    let id: String
    let name: String
    let group: Bool
    var portrait: Data?

    init(_ recipient: ShareRecipient, scope: UUID) {
        id = scope.uuidString + ":" + recipient.id
        name = recipient.name
        group = recipient.isGroup
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: group ? "Group" : "Bot",
                              image: PickerPortrait.image(portrait, group: group))
    }

    struct Recipients: EntityStringQuery {
        private func matches(_ include: (HermieRecipient) -> Bool) async -> [HermieRecipient] {
            guard let list = ShareBox.shared?.directory else { return [] }
            let recipients = list.recipients.filter { include(HermieRecipient($0, scope: list.scope)) }
            return await MainActor.run {
                recipients.map {
                    var entity = HermieRecipient($0, scope: list.scope)
                    entity.portrait = PickerPortrait.png($0.faces)
                    return entity
                }
            }
        }

        func suggestedEntities() async throws -> [HermieRecipient] {
            await matches { _ in true }
        }

        func entities(for identifiers: [String]) async throws -> [HermieRecipient] {
            await matches { identifiers.contains($0.id) }
        }

        func entities(matching string: String) async throws -> [HermieRecipient] {
            await matches { $0.name.localizedCaseInsensitiveContains(string) }
        }
    }
}

struct OpenHermieBot: AppIntent {
    static let title: LocalizedStringResource = "Open Bot"
    static let description = IntentDescription("Choose a bot or group. Optionally start a voice message to review before sending.")
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    @Parameter(title: "Bot or group") var bot: HermieRecipient
    @Parameter(title: "Start recording", default: false) var record: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$bot)") { \.$record }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        ShareBridge.shared.request(bot.id, record: record)
        return .result()
    }
}

struct TalkToHermieBot: AppIntent {
    static let title: LocalizedStringResource = "Talk to Bot"
    static let description = IntentDescription("Record a voice message to review before sending.")
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    @Parameter(title: "Bot or group") var bot: ControlDestination

    static var parameterSummary: some ParameterSummary { Summary("Talk to \(\.$bot)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        ShareBridge.shared.requestControl(bot.id, record: true)
        return .result()
    }
}

struct HermieActions: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TalkToHermieBot(),
                    phrases: ["Talk to \(\.$bot) in \(.applicationName)", "Talk to my bot in \(.applicationName)"],
                    shortTitle: "Talk to Bot", systemImageName: "mic.fill")
        AppShortcut(intent: OpenHermieBot(),
                    phrases: ["Open my bot in \(.applicationName)", "Open \(\.$bot) in \(.applicationName)"],
                    shortTitle: "Open Bot", systemImageName: "bubble.left")
    }
}
