import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit

extension EnvironmentValues {
    /// Goes to a bot's chat, from its name in a message. Set by whoever holds the navigation
    /// path; without it the chat screen opens the bot's chat on top of itself.
    @Entry var openBot: ((Bot.ID) -> Void)? = nil
}

/// Text in which a bot named by its handle is drawn as that bot: its small face and its name
/// in bold, the name leading to its chat (`Mentions.link`), with nothing else drawn: the link
/// takes the words' own colour.
enum MentionText {
    /// The text as one `Text`, faces set in the line. Plain text where nothing is marked.
    /// On a bubble of a bot's colour, a face of that same colour would vanish into it (the
    /// main bot's ink on ink): it is drawn in the colour of the bubble's words instead.
    @MainActor
    static func text(_ text: AttributedString, size: CGFloat, dark: Bool, bubble: AvatarColor? = nil) -> Text {
        guard text.runs.contains(where: { $0[MentionKey.self] != nil }) else { return Text(text) }
        var result = Text(verbatim: "")
        var faceFor: MentionBook.Entry?
        for run in text.runs {
            var piece = AttributedString(text[run.range])
            if let entry = run[MentionKey.self] {
                // One face for a name, however many runs its letters fall in.
                if entry != faceFor, case let shown = entry.look.onBubble(bubble, dark: dark), let face = face(shown.look, side: size, dark: shown.dark) {
                    result = Text("\(result)\(Text(Image(uiImage: face)).baselineOffset(-size * 0.18))\u{202F}")
                }
                faceFor = entry
                piece.link = Mentions.link(to: entry.id)
            } else {
                faceFor = nil
            }
            result = Text("\(result)\(Text(piece))")
        }
        return result
    }

    private struct FaceKey: Hashable {
        let look: AvatarLook
        let side: Int
        let dark: Bool
    }

    @MainActor private static var faces: [FaceKey: UIImage] = [:]

    /// A bot's face as a picture to set in a line, the same one each time for a look, size
    /// and appearance.
    @MainActor
    static func face(_ look: AvatarLook, side: CGFloat, dark: Bool) -> UIImage? {
        let key = FaceKey(look: look, side: Int((side * 2).rounded()), dark: dark)
        if let kept = faces[key] { return kept }
        let renderer = ImageRenderer(content: BotAvatar(look, size: side).environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = 3
        guard let image = renderer.uiImage else { return nil }
        if faces.count > 400 { faces.removeAll() }
        faces[key] = image
        return image
    }
}
