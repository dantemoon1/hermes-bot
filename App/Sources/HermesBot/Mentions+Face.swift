import AppKit
import HermesBotCore
import HermesBotUI
import SwiftUI

extension Mentions {
    private struct FaceKey: Hashable {
        let look: AvatarLook
        let side: Int
        let dark: Bool
    }

    private static var faces: [FaceKey: NSTextAttachment] = [:]

    /// A bot's face as a picture to set in a line of text. The same one each time for a
    /// look, size and appearance: text holding a new attachment is other text to AppKit,
    /// which compares them by which they are, so a redraw would lay the whole of it out again.
    static func face(_ look: AvatarLook, side: CGFloat, dark: Bool) -> NSTextAttachment? {
        let key = FaceKey(look: look, side: Int((side * 2).rounded()), dark: dark)
        if let kept = faces[key] { return kept }
        let renderer = ImageRenderer(content: BotAvatar(look, size: side).environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return nil }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -(side * 0.18).rounded(), width: side, height: side)
        if faces.count > 400 { faces.removeAll() }
        faces[key] = attachment
        return attachment
    }
}
