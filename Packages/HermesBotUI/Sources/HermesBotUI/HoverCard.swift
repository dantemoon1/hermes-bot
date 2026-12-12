import SwiftUI

/// What the card beside a face under the pointer says: whose face it is and the last thing
/// said there, as the open sidebar's row has it.
struct HoverCard {
    enum Face {
        case bot(AvatarLook, FaceWork?)
        case group([AvatarLook])
    }

    let name: String
    let face: Face
    let preview: String
}

extension View {
    /// Shows a card beside this face while the pointer is on it, drawn by the `hoverCards`
    /// around the sidebar it is in.
    func hoverCard(_ card: HoverCard, isOn: Bool) -> some View {
        modifier(HoverCardSource(card: card, isOn: isOn))
    }

    /// Draws the card of whichever face in here the pointer is on, over whatever is beside
    /// the sidebar. The faces only say where they are, so a card is never cut by a list that
    /// scrolls. It takes no clicks.
    public func hoverCards(isHidden: Bool) -> some View {
        overlayPreferenceValue(PointedCard.self) { HoverCardLayer(pointed: $0) }
            .environment(\.hidesHoverCards, isHidden)
    }
}

extension EnvironmentValues {
    @Entry var hidesHoverCards = false
}

/// The card to show, and the face it stands beside.
private struct PointedCard: PreferenceKey {
    struct Pointed {
        let id: UUID
        let card: HoverCard
        let face: Anchor<CGRect>
    }

    static var defaultValue: Pointed? { nil }
    static func reduce(value: inout Pointed?, nextValue: () -> Pointed?) { value = value ?? nextValue() }
}

private struct HoverCardSource: ViewModifier {
    let card: HoverCard
    let isOn: Bool
    @State private var id = UUID()
    @State private var isPointed = false
    @Environment(\.hidesHoverCards) private var isHidden

    func body(content: Content) -> some View {
        if isOn {
            content
                // Each move of the pointer, not only its arrival: a face that has moved, or come
                // out from under a menu or a panel, is not known to be under the pointer still,
                // so its card goes until the pointer says so.
                .onContinuousHover { phase in
                    switch phase {
                    case .active: isPointed = !isHidden
                    case .ended: isPointed = false
                    }
                }
                .onChange(of: isHidden) { if isHidden { isPointed = false } }
                .onGeometryChange(for: CGPoint.self, of: { $0.frame(in: .global).origin }) { _ in isPointed = false }
                .anchorPreference(key: PointedCard.self, value: .bounds) { isPointed ? PointedCard.Pointed(id: id, card: card, face: $0) : nil }
        } else {
            content
        }
    }
}

private struct HoverCardLayer: View {
    let pointed: PointedCard.Pointed?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .topLeading) {
                if let pointed {
                    let face = space[pointed.face]
                    HoverCardView(card: pointed.card)
                        .fixedSize()
                        .frame(height: face.height)
                        .offset(x: face.maxX + 10, y: face.minY)
                        .id(pointed.id)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: pointed?.id)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct HoverCardView: View {
    let card: HoverCard
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                switch card.face {
                case .bot(let look, let work): BotAvatar(look, size: 16, work: work)
                // Laid out as tall as a bot's face, so a group's card has the spacing of a bot's.
                // Four faces at most: a "+2" could not be read this small.
                case .group(let looks): GroupCluster(looks: Array(looks.prefix(4)), ground: theme.control, side: 20).frame(height: 16)
                }
                Text(verbatim: card.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
            }
            if !card.preview.isEmpty {
                Text(verbatim: card.preview)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 220, alignment: .leading)
        .background(theme.control, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 6, y: 2)
    }
}
