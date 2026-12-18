import HermesBotCore
import HermesBotUI
import SwiftUI

/// A floating switch that tracks the finger as it turns the phone’s pages.
struct ModePill: View {
    let roster: RosterModel
    let turn: ModeTurn
    let hasChats: Bool
    var body: some View {
        ModeButtons(progress: turn.progress, selected: turn.selected(roster), hasChats: hasChats,
                    botsDot: roster.botsNeedAttention, chatsDot: roster.chatsNeedAttention) {
            turn.select($0, on: roster)
        }
    }
}

/// The sample can show the same controls without touching the real roster or its preferences.
struct ModeButtons: View {
    let progress: CGFloat
    let selected: ModeTurn.Page
    let hasChats: Bool
    let botsDot: Bool
    let chatsDot: Bool
    let select: (ModeTurn.Page) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let side: CGFloat = 52
    private static let gap: CGFloat = 2

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: Self.gap) {
            button(.spaces, theme)
            button(.bots, theme)
            if hasChats { button(.chats, theme) }
        }
        // The chosen side as a floating tab bar's is, a faint fill on the glass (Neon).
        .background(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(theme.isDark ? 0.16 : 0.08))
                .frame(width: Self.side)
                .offset(x: progress * (Self.side + Self.gap))
        }
        .padding(3)
        .glassEffect(.regular.interactive(), in: Capsule())
        .sensoryFeedback(.selection, trigger: selected)
    }

    private func button(_ mode: ModeTurn.Page, _ theme: Theme) -> some View {
        let isInSight = progress.rounded() == CGFloat(mode.rawValue)
        let dot = !isInSight && ((mode == .bots && botsDot) || (mode == .chats && chatsDot))
        let chosen = min(max((0.8 - abs(progress - CGFloat(mode.rawValue))) / 0.6, 0), 1)
        let name = mode == .spaces ? "Spaces" : mode == .bots ? "Bots" : "Chats"
        return Button { select(mode) } label: {
            Group {
                if mode == .bots {
                    BotsModeGlyph(size: 21, lineWidth: 1.6 + 0.2 * chosen)
                } else {
                    Image(systemName: mode == .spaces ? "square.stack" : "bubble.left.and.bubble.right")
                        .font(.system(size: 16, weight: isInSight ? .semibold : .regular))
                }
            }
            .foregroundStyle(Color.secondary.mix(with: .primary, by: chosen))
            .frame(width: Self.side, height: 38)
            .overlay(alignment: .topTrailing) {
                Circle().fill(theme.unread).frame(width: 7, height: 7)
                    .scaleEffect(dot ? 1 : 0.4)
                    .opacity(dot ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: dot)
                    .offset(x: -9, y: 6)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(StillButtonStyle())
        .accessibilityLabel(dot ? "\(name), unread" : name)
        .accessibilityAddTraits(selected == mode ? .isSelected : [])
    }
}

/// Nothing of its own while pressed: the plain style's dimming lasts into the turn.
private struct StillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
