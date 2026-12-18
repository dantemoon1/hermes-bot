import AppIntents
import Foundation

/// A bot-only picker over the existing Controls directory. Widget configuration
/// can outlive the recipient or the whole account, so look up the current name
/// by opaque ID again before every timeline, in the person's chosen order.
struct FavoriteBot: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Bot")
    static let defaultQuery = FavoriteDirectory()

    static let favoritesKind = "Hermie.Favorites"
    static let singleKind = "Hermie.Bot"

    let id: String
    let name: String
    let portrait: Data?

    @MainActor init(_ destination: ControlDestination) {
        id = destination.id
        name = destination.name
        portrait = PickerPortrait.png(destination.faces)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: PickerPortrait.image(portrait, group: false))
    }

    static func resolve(_ ids: [String], in directory: [ControlDestination]) -> [ControlDestination] {
        var seen = Set<String>()
        return ids.compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return directory.first { !$0.group && $0.id == id }
        }
    }

    struct FavoriteDirectory: EntityStringQuery {
        func suggestedEntities() async throws -> [FavoriteBot] {
            await Self.prepare(ControlDestination.read().filter { !$0.group })
        }

        func entities(for identifiers: [String]) async throws -> [FavoriteBot] {
            await Self.prepare(FavoriteBot.resolve(identifiers, in: ControlDestination.read()))
        }

        func entities(matching string: String) async throws -> [FavoriteBot] {
            await Self.prepare(ControlDestination.read().filter { !$0.group && $0.name.localizedCaseInsensitiveContains(string) })
        }

        @MainActor private static func prepare(_ matches: [ControlDestination]) -> [FavoriteBot] {
            matches.map { FavoriteBot($0) }
        }
    }
}
