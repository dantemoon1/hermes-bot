import AppKit
import HermesBotUI
import SwiftUI

/// The icon chosen in Settings, on this Mac. macOS reads an app's icon from its signed
/// bundle, which nothing may write into, so a choice can show only where the running app
/// gives its own: the Dock and the app switcher, while Hermie is open. Elsewhere (Finder,
/// the Dock once it quits, Spotlight, notifications) macOS shows the bundle's icon in the
/// person's icon style for every app.
enum DockIcon {
    @MainActor
    static func show(_ choice: AppIconChoice) {
        guard let look = choice.look else {
            // The bundle's own, in the system's style.
            NSApp.applicationIconImage = nil
            return
        }
        let renderer = ImageRenderer(content: AppIconArt(side: 512, look: look))
        renderer.scale = 2
        NSApp.applicationIconImage = renderer.nsImage
    }

    /// What is chosen on this Mac.
    static var chosen: AppIconChoice {
        UserDefaults.standard.string(forKey: AppIconChoice.key).flatMap(AppIconChoice.init(rawValue:)) ?? .automatic
    }
}
