import SwiftUI

/// The faces of a group's bots, overlapping in a row: three at most, then how many more.
public struct GroupFaces: View {
    let looks: [AvatarLook]
    var size: CGFloat = 24
    /// What the faces sit on, for the ring that parts one from the next.
    let ground: Color
    var isWorking = false
    @Environment(\.colorScheme) private var scheme

    public init(looks: [AvatarLook], size: CGFloat = 24, ground: Color, isWorking: Bool = false) {
        self.looks = looks
        self.size = size
        self.ground = ground
        self.isWorking = isWorking
    }

    public static let most = 3

    public var body: some View {
        let theme = Theme(scheme)
        let shown = Array(looks.prefix(Self.most))
        let more = looks.count - shown.count
        HStack(spacing: -size * 0.3) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, look in
                BotAvatar(look, size: size, isWorking: isWorking && index == 0)
                    .background(Circle().fill(ground).padding(-1.5))
                    .zIndex(Double(shown.count - index))
            }
            if more > 0 {
                Text("+\(more)")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: size, height: size)
                    .background(theme.raised, in: Circle())
                    .overlay(Circle().strokeBorder(theme.hairline))
                    .background(Circle().fill(ground).padding(-1.5))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The same faces gathered into the slot a bot's face has, in a row and in the rail: two on
/// a slant, three in a triangle, four in a square, and past four three with how many more.
public struct GroupCluster: View {
    let looks: [AvatarLook]
    let ground: Color
    /// The side of the square the faces are gathered into.
    var side: CGFloat = 44
    @Environment(\.colorScheme) private var scheme

    public init(looks: [AvatarLook], ground: Color, side: CGFloat = 44) {
        self.looks = looks
        self.ground = ground
        self.side = side
    }

    /// Where each face's centre is, as parts of the side, and how big a face is beside it.
    public static func places(for count: Int) -> (size: CGFloat, at: [CGPoint]) {
        switch count {
        case ...1: (0.82, [CGPoint(x: 0.5, y: 0.5)])
        case 2: (0.58, [CGPoint(x: 0.31, y: 0.31), CGPoint(x: 0.69, y: 0.69)])
        case 3: (0.5, [CGPoint(x: 0.5, y: 0.26), CGPoint(x: 0.25, y: 0.72), CGPoint(x: 0.75, y: 0.72)])
        default: (0.48, [CGPoint(x: 0.25, y: 0.25), CGPoint(x: 0.75, y: 0.25), CGPoint(x: 0.25, y: 0.75), CGPoint(x: 0.75, y: 0.75)])
        }
    }

    public var body: some View {
        let theme = Theme(scheme)
        let shown = Array(looks.prefix(looks.count > 4 ? 3 : 4))
        let more = looks.count - shown.count
        let (part, places) = Self.places(for: shown.count + (more > 0 ? 1 : 0))
        let size = (side * part).rounded()
        ZStack {
            // None of its bots is on the gateway any more: a plain mark, not an empty slot.
            if looks.isEmpty {
                Image(systemName: "person.2")
                    .font(.system(size: side * 0.36))
                    .foregroundStyle(theme.secondaryText)
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { index, look in
                BotAvatar(look, size: size)
                    .background(Circle().fill(ground).padding(-1))
                    .position(x: places[index].x * side, y: places[index].y * side)
            }
            if more > 0, let last = places.last {
                Text("+\(more)")
                    .font(.system(size: max(8, size * 0.42), weight: .medium))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: size, height: size)
                    .background(theme.raised, in: Circle())
                    .overlay(Circle().strokeBorder(theme.hairline))
                    .position(x: last.x * side, y: last.y * side)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}
