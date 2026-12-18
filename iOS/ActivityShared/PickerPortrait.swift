import AppIntents
import HermesBotUI
import SwiftUI

/// Prepare transparent portraits only for the entities returned to a system picker.
/// These bytes are transient, never part of the shared directory or an action.
enum PickerPortrait {
    // The system asks for the same artwork across Open, Talk and Favorites,
    // including during search. Cache only the style, never recipient identity.
    @MainActor private static var images: [[AvatarLook]: Data] = [:]

    @MainActor static func png(_ looks: [AvatarLook]?) -> Data? {
        guard let looks, let first = looks.first else { return nil }
        let key = Array(looks.prefix(2))
        if let hit = images[key] { return hit }
        let art = ZStack {
            if looks.count > 1 {
                AvatarPortrait(looks[1], outlineInk: true).frame(width: 24, height: 24).offset(x: 5, y: -4)
                AvatarPortrait(first, outlineInk: true).frame(width: 24, height: 24).offset(x: -5, y: 4)
            } else {
                AvatarPortrait(first, outlineInk: true).frame(width: 35, height: 35)
            }
        }
        .frame(width: 32, height: 32)
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: art)
        renderer.scale = 3
        guard let png = renderer.uiImage?.pngData() else { return nil }
        if images.count >= 128 { images.removeAll(keepingCapacity: true) }
        images[key] = png
        return png
    }

    static func image(_ data: Data?, group: Bool) -> DisplayRepresentation.Image {
        if let data { return .init(data: data, isTemplate: false) }
        return .init(systemName: group ? "person.2" : "bubble.left")
    }
}
