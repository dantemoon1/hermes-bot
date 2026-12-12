import HermesBotCore
import HermesBotUI
import SwiftUI

/// Bots and Chats, as a small pill floating at the foot of the list screens: the Mac's
/// two-icon switch, sized for a finger. The mode not showing carries the blue dot when it
/// has something unread or a question waiting. The chosen side goes with the pages as they
/// turn, and the icons and the dot with it.
struct ModePill: View {
    let roster: RosterModel
    let turn: ModeTurn
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let side: CGFloat = 52
    private static let gap: CGFloat = 2

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: Self.gap) {
            button(.bots, theme)
            button(.chats, theme)
        }
        // The chosen side as a floating tab bar's is, a faint fill on the glass.
        .background(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(theme.isDark ? 0.16 : 0.08))
                .frame(width: Self.side)
                .offset(x: turn.progress * (Self.side + Self.gap))
        }
        .padding(3)
        .glassEffect(.regular.interactive(), in: Capsule())
        .sensoryFeedback(.selection, trigger: roster.appMode)
    }

    private func button(_ mode: AppMode, _ theme: Theme) -> some View {
        let isInSight = turn.nearest == mode
        let dot = !isInSight && (mode == .bots ? roster.botsNeedAttention : roster.chatsNeedAttention)
        // From one icon to the other over the middle of the turn.
        let turned = min(max((turn.progress - 0.2) / 0.6, 0), 1)
        let chosen = mode == .bots ? 1 - turned : turned
        return Button { roster.appMode = mode } label: {
            Group {
                if mode == .bots {
                    BotsModeGlyph(size: 21, lineWidth: 1.6 + 0.2 * chosen)
                } else {
                    Image(systemName: "bubble.left.and.bubble.right")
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
        .accessibilityLabel(dot ? "\(mode.label), unread" : mode.label)
        .accessibilityAddTraits(roster.appMode == mode ? .isSelected : [])
    }
}

/// Nothing of its own while pressed: the plain style's dimming lasts into the turn.
private struct StillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
