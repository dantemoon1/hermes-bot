import SwiftUI

/// The bubble around what the person sent. It takes the colour of the bot they are talking
/// to; the main bot's is ink, and so is a chat's with no bot of its own (a group, a regular
/// chat) and every chat's once the person has turned the colour off in Settings.
public enum SentBubble {
    /// Where the setting is kept on this device, and what it is called in Settings. On until
    /// turned off.
    public static let colorKey = "botColoredBubbles"
    public static let colorLabel = "Match bubbles to bot color"

    public static func color(for look: AvatarLook?, takesBotColor: Bool) -> AvatarColor {
        takesBotColor ? look?.color ?? .ink : .ink
    }
}

extension AvatarColor {
    /// Words on a bubble of this colour: dark on the light ones, light on the rest. Orange
    /// is light enough in dark mode to take dark words.
    public func words(_ scheme: ColorScheme) -> Color {
        hasLightWords(dark: scheme == .dark) ? .white : Color(hex: 0x161616)
    }

    /// Whether those words are light.
    public func hasLightWords(dark: Bool) -> Bool {
        switch self {
        case .ink: !dark
        case .yellow, .green, .teal: false
        case .orange: !dark
        default: true
        }
    }

    /// Behind what is found in those words: lighter than the bubble under dark words, darker
    /// under light ones, so the words stay readable.
    public func findMatch(_ scheme: ColorScheme) -> Color {
        if self == .ink { return words(scheme).opacity(0.22) }
        return hasLightWords(dark: scheme == .dark) ? .black.opacity(0.25) : .white.opacity(0.45)
    }
}

extension AvatarLook {
    /// How to draw this face in a line of words on a bubble: the look, and the appearance to
    /// draw it in. A face of the bubble's own colour would vanish into it (the main bot's ink
    /// on ink), so it takes the colour of the bubble's words instead.
    public func onBubble(_ bubble: AvatarColor?, dark: Bool) -> (look: AvatarLook, dark: Bool) {
        guard let bubble, color == bubble else { return (self, dark) }
        // Ink is white in dark and near-black in light, as the words are.
        return (AvatarLook(shape: shape, color: .ink), bubble.hasLightWords(dark: dark))
    }
}

/// Over the first message said since a chat was last read, when it is opened.
public struct NewLine: View {
    private let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    public init(size: CGFloat) { self.size = size }

    public var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 8) {
            theme.unread.opacity(0.6).frame(height: 1)
            Text("NEW")
                .font(.system(size: size, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(theme.unread)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("New messages")
    }
}
