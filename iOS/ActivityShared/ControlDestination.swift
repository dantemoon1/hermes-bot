import AppIntents
import Foundation
import HermesBotUI
import WidgetKit

/// Names, opaque IDs and local face styles only. The container is separate
/// from saved shares, gateway credentials and notification keys.
struct ControlDestination: AppEntity, Codable, Equatable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Bot or group")
    static let defaultQuery = Directory()
    let id: String
    let name: String
    let group: Bool
    var faces: [AvatarLook]?
    private(set) var portrait: Data?

    enum CodingKeys: CodingKey { case id, name, group, faces }

    @MainActor func forPicker() -> Self {
        var copy = self
        copy.portrait = PickerPortrait.png(faces)
        return copy
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: group ? "Group" : "Bot",
                              image: PickerPortrait.image(portrait, group: group))
    }

    private static var file: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.dantemoon1.hermes-bot.ios.controls")?
            .appending(path: "Recipients.json")
    }

    static func read() -> [Self] {
        guard let file, let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    #if !HERMIE_WIDGET
    static func publish(_ recipients: [Self]) {
        guard let file else { return }
        if recipients.isEmpty {
            try? FileManager.default.removeItem(at: file)
        } else {
            guard read() != recipients else { return }
            do {
                try JSONEncoder().encode(recipients).write(to: file, options: [.atomic, .completeFileProtection])
            } catch {
                // Atomic replacement failed. The last good directory still
                // belongs to the picker. The app revalidates every invocation.
                return
            }
            var local = file
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? local.setResourceValues(values)
        }
        ControlCenter.shared.reloadAllControls()
    }
    #endif

    struct Directory: EntityStringQuery {
        func suggestedEntities() async throws -> [ControlDestination] {
            await Self.prepare(ControlDestination.read())
        }

        func entities(for identifiers: [String]) async throws -> [ControlDestination] {
            await Self.prepare(ControlDestination.read().filter { identifiers.contains($0.id) })
        }

        func entities(matching string: String) async throws -> [ControlDestination] {
            await Self.prepare(ControlDestination.read().filter { $0.name.localizedCaseInsensitiveContains(string) })
        }

        @MainActor private static func prepare(_ matches: [ControlDestination]) -> [ControlDestination] {
            matches.map { $0.forPicker() }
        }
    }
}

/// The system runs this foreground intent in the containing app after unlock.
/// No URL scheme can trigger recording. A control carries only its original ID.
struct UseHermieControl: AppIntent {
    static let title: LocalizedStringResource = "Open Hermie Control"
    static let isDiscoverable = false
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    @Parameter(title: "Recipient") var token: String
    @Parameter(title: "Start recording") var record: Bool

    init() {}
    init(_ recipient: ControlDestination?, record: Bool) {
        self.token = recipient?.id ?? ""
        self.record = record
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !HERMIE_WIDGET
        ShareBridge.shared.requestControl(token, record: record)
        #endif
        return .result()
    }
}

extension ControlDestination {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        group = try values.decode(Bool.self, forKey: .group)
        // A newer app may have introduced an unfamiliar style. Keep the
        // destination available, while still requiring every routing field.
        if let looks = try? values.decode([AvatarLook].self, forKey: .faces) {
            faces = Array(looks.prefix(group ? 2 : 1))
        }
    }
}
