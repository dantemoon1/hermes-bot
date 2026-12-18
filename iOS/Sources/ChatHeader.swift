import HermesBotUI
import SwiftUI

/// The top of a chat on a phone: Back at the left and the chat's own control at the
/// right on one line, and in the middle the bot's face, large, with its name in a small pill
/// under it, over the face's foot. It stays as it is while the chat scrolls under it. The
/// wide layout keeps the Mac's bar.
enum ChatHeader {
    /// From the bar's top to the middle of the line its round buttons are on: low enough
    /// that a bot's face, taller than they are, stays inside the bar where there is no status
    /// bar above it (a phone on its side).
    static let line: CGFloat = 7 + 22
    /// A bot's face in the middle, a little larger than the buttons beside it (a face fills
    /// about nine tenths of its frame), its middle on their line.
    static let face: CGFloat = 58
    /// A group's faces, in a row, smaller so that three and how many more still fit between
    /// the buttons (Neon).
    static let groupFace: CGFloat = 40
    /// The name's pill under a face, and how far it lies over the face's foot: further over a
    /// bot's, whose drawn shape stops short of its frame (Neon).
    static let pill: CGFloat = 30
    static let overlap: CGFloat = 9
    static let groupOverlap: CGFloat = 6
    /// How far under the bar a chat's first row begins. The bar is the chat's own
    /// (`safeAreaBar`), so the chat begins below it whatever its height, and scrolls up
    /// under it into the system's scroll edge effect.
    static let contentGap: CGFloat = 6
}

/// A face, or a group's faces, with a name in a small pill under it: the middle of a chat's
/// top on a phone. What it is a button for is the caller's.
struct FacedName<Face: View>: View {
    let title: String
    var faceSize = ChatHeader.face
    var overlap = ChatHeader.overlap
    @ViewBuilder let face: Face
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: -overlap) {
            face
                .frame(minWidth: faceSize)
                .frame(height: faceSize)
            HeaderPill(title: title, height: ChatHeader.pill, size: 15, theme: theme)
        }
        .padding(.top, ChatHeader.line - faceSize / 2)
        .contentShape(Rectangle())
    }
}

/// A name in a capsule of the bar's own look, as its round buttons are drawn: Liquid Glass on
/// a phone's chat header.
struct HeaderPill: View {
    let title: String
    var height: CGFloat = 44
    var size: CGFloat = 17
    let theme: Theme
    @Environment(\.glassControls) private var isGlass

    var body: some View {
        Text(verbatim: title)
            .font(.system(size: size, weight: size < 17 ? .semibold : .medium))
            .lineLimit(1)
            .padding(.horizontal, height < 44 ? 12 : 16)
            .frame(height: height)
            .floating(in: Capsule(), theme: theme, glass: isGlass)
    }
}
