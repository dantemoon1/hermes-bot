import SwiftUI

/// How large the sidebar's parts are: the Mac's, or a little larger for a finger.
public struct SidebarMetrics: Sendable {
    var rowHeight: CGFloat
    var face: CGFloat
    var title: CGFloat
    var preview: CGFloat
    var chatRowHeight: CGFloat
    var chatTitle: CGFloat
    var chatPreview: CGFloat
    var heading: CGFloat
    var tile: CGFloat
    var tileFace: CGFloat
    var tileName: CGFloat
    var railFace: CGFloat
    var railButton: CGFloat
    var badge: CGFloat
    var modeButton: CGSize
    var modeGlyph: CGFloat
    /// The card beside a face under the pointer, over the chat: on a Mac only.
    var showsHoverCard = true

    public static let desktop = SidebarMetrics(
        rowHeight: 58, face: 34, title: 14, preview: 13, chatRowHeight: 52, chatTitle: 13.5, chatPreview: 12.5, heading: 11.5,
        tile: 94, tileFace: 56, tileName: 12, railFace: 36, railButton: 34, badge: 34, modeButton: CGSize(width: 28, height: 26), modeGlyph: 14)
    public static let touch = SidebarMetrics(
        rowHeight: 64, face: 40, title: 16, preview: 14, chatRowHeight: 60, chatTitle: 16, chatPreview: 14, heading: 13,
        tile: 104, tileFace: 62, tileName: 13, railFace: 40, railButton: 44, badge: 36, modeButton: CGSize(width: 40, height: 36), modeGlyph: 17, showsHoverCard: false)
}

/// The light on a sidebar's row: whole on the one showing, faint under the pointer.
private struct SidebarLight: ViewModifier {
    let isSelected: Bool
    let isHovered: Bool
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: radius)
                    .fill(Theme(scheme).surface.opacity(isSelected ? 1 : isHovered ? 0.55 : 0))
                    // Only the light fades; the face keeps its own timing.
                    .animation(.easeOut(duration: 0.15), value: isHovered)
            }
            .contentShape(RoundedRectangle(cornerRadius: radius))
    }
}

/// The main bot's tile at the top of the sidebar.
public struct MainBotTile: View {
    let title: String
    let look: AvatarLook
    /// The last thing said, for the card shown beside the tile under the pointer.
    let preview: String
    /// What the bot is waiting on the person for, if anything.
    var waiting: String?
    let isUnread: Bool
    /// What the bot is up to, for its face.
    let work: FaceWork?
    let isSelected: Bool
    /// In the rail: a smaller tile with no name under the face.
    var isCompact = false
    var metrics = SidebarMetrics.desktop
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    public init(title: String, look: AvatarLook, preview: String, waiting: String? = nil, isUnread: Bool, work: FaceWork?, isSelected: Bool, isCompact: Bool = false, metrics: SidebarMetrics = .desktop, select: @escaping () -> Void) {
        (self.title, self.look, self.preview, self.waiting) = (title, look, preview, waiting)
        (self.isUnread, self.work, self.isSelected, self.isCompact) = (isUnread, work, isSelected, isCompact)
        (self.metrics, self.select) = (metrics, select)
    }

    public var body: some View {
        let theme = Theme(scheme)
        let side: CGFloat = isCompact ? 56 : metrics.tile
        Button(action: select) {
            VStack(spacing: 6) {
                BotAvatar(look, size: isCompact ? 40 : metrics.tileFace, work: work)
                    // In the rail, at the foot of the face as on the other faces there.
                    .overlay(alignment: isCompact ? .bottomTrailing : .topTrailing) {
                        if isUnread {
                            // On the edge of the face, where a badge sits.
                            Circle().fill(theme.unread).frame(width: 10, height: 10)
                                .offset(x: isCompact ? 1 : -3, y: isCompact ? 1 : 3)
                                .accessibilityLabel(waiting == nil ? "Unread" : "Waiting for you")
                        }
                    }
                if !isCompact {
                    Text(verbatim: title)
                        .font(.system(size: metrics.tileName))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                }
            }
            .frame(width: side, height: side)
            // Under the pointer it lights a little, as the reference does; the chosen one stays lit.
            .modifier(SidebarLight(isSelected: isSelected, isHovered: isHovered, radius: 15))
        }
        .buttonStyle(.plain)
        // In the rail its name is not written under it.
        .accessibilityLabel(waiting.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
        // A bot looks at the pointer only while the pointer is on that bot.
        .avatarsFollowPointer()
        .hoverCard(HoverCard(name: title, face: .bot(look, work), preview: preview), isOn: metrics.showsHoverCard)
    }
}

/// The dot on a face in the rail: on its edge, ringed in the sidebar's colour.
private struct RailDot: View {
    let label: String
    let theme: Theme

    var body: some View {
        Circle().fill(theme.unread).frame(width: 9, height: 9)
            .overlay(Circle().strokeBorder(theme.sidebar, lineWidth: 1.5))
            .offset(x: 1, y: 1)
            .accessibilityLabel(label)
    }
}

/// A bot in the rail: its face alone, its name and the last thing said on a card under the pointer.
public struct RailFace: View {
    let title: String
    let look: AvatarLook
    let preview: String
    var waiting: String?
    let isUnread: Bool
    /// What the bot is up to, for its face.
    let work: FaceWork?
    let isSelected: Bool
    var metrics = SidebarMetrics.desktop
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    public init(title: String, look: AvatarLook, preview: String, waiting: String? = nil, isUnread: Bool, work: FaceWork?, isSelected: Bool, metrics: SidebarMetrics = .desktop, select: @escaping () -> Void) {
        (self.title, self.look, self.preview, self.waiting, self.isUnread) = (title, look, preview, waiting, isUnread)
        (self.work, self.isSelected, self.metrics, self.select) = (work, isSelected, metrics, select)
    }

    public var body: some View {
        let theme = Theme(scheme)
        Button(action: select) {
            BotAvatar(look, size: metrics.railFace, work: work)
                .overlay(alignment: .bottomTrailing) {
                    if isUnread { RailDot(label: waiting == nil ? "Unread" : "Waiting for you", theme: theme) }
                }
                .frame(width: 56, height: 56)
                .modifier(SidebarLight(isSelected: isSelected, isHovered: isHovered, radius: 12))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .avatarsFollowPointer()
        .hoverCard(HoverCard(name: title, face: .bot(look, work), preview: preview), isOn: metrics.showsHoverCard)
        .help(metrics.showsHoverCard ? "" : waiting.map { "\(title) — \($0)" } ?? title)
        .accessibilityLabel(waiting.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A group chat in the rail of faces.
public struct GroupRailFace: View {
    let name: String
    let looks: [AvatarLook]
    let preview: String
    let isUnread: Bool
    let isSelected: Bool
    var metrics = SidebarMetrics.desktop
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    public init(name: String, looks: [AvatarLook], preview: String, isUnread: Bool, isSelected: Bool, metrics: SidebarMetrics = .desktop, select: @escaping () -> Void) {
        (self.name, self.looks, self.preview, self.isUnread) = (name, looks, preview, isUnread)
        (self.isSelected, self.metrics, self.select) = (isSelected, metrics, select)
    }

    public var body: some View {
        let theme = Theme(scheme)
        Button(action: select) {
            GroupCluster(looks: looks, ground: isSelected ? theme.surface : theme.sidebar)
                .overlay(alignment: .bottomTrailing) {
                    if isUnread { RailDot(label: "Unread", theme: theme) }
                }
                .frame(width: 56, height: 56)
                .modifier(SidebarLight(isSelected: isSelected, isHovered: isHovered, radius: 12))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .hoverCard(HoverCard(name: name, face: .group(looks), preview: preview), isOn: metrics.showsHoverCard)
        .help(metrics.showsHoverCard ? "" : name)
        .accessibilityLabel("\(name), group chat")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// One of the rail's buttons at its foot: a glyph alone, lit under the pointer.
public struct RailButton: View {
    let symbol: String
    let label: String
    var metrics = SidebarMetrics.desktop
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    public init(symbol: String, label: String, metrics: SidebarMetrics = .desktop, action: @escaping () -> Void) {
        (self.symbol, self.label, self.metrics, self.action) = (symbol, label, metrics, action)
    }

    public var body: some View {
        let theme = Theme(scheme)
        WhenHovered { isHovered in
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: metrics.railButton > 40 ? 18 : 15))
                    .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                    .frame(width: metrics.railButton, height: metrics.railButton)
                    .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A bot's row in the sidebar: its face, its name and the last thing said.
public struct BotRow: View {
    let title: String
    let look: AvatarLook
    /// The last thing said, without the marks that lay a reply out: "## Plan" reads "Plan".
    let preview: String
    /// What the bot is waiting on the person for, if anything.
    var waiting: String?
    let isUnread: Bool
    /// What the bot is up to, for its face.
    let work: FaceWork?
    let isSelected: Bool
    var metrics = SidebarMetrics.desktop
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    public init(title: String, look: AvatarLook, preview: String, waiting: String? = nil, isUnread: Bool, work: FaceWork?, isSelected: Bool, metrics: SidebarMetrics = .desktop, select: @escaping () -> Void) {
        (self.title, self.look, self.preview, self.waiting) = (title, look, preview, waiting)
        (self.isUnread, self.work, self.isSelected, self.metrics, self.select) = (isUnread, work, isSelected, metrics, select)
    }

    public var body: some View {
        let theme = Theme(scheme)
        Button(action: select) {
            HStack(spacing: 12) {
                BotAvatar(look, size: metrics.face, work: work)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title)
                        .font(.system(size: metrics.title, weight: .medium))
                        .foregroundStyle(theme.text)
                    if !preview.isEmpty {
                        Text(verbatim: preview)
                            .font(.system(size: metrics.preview))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if isUnread {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                        .padding(.trailing, 4)
                        .accessibilityLabel(waiting == nil ? "Unread" : "Waiting for you")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: metrics.rowHeight)
            // Under the pointer it lights a little, as the reference does; the chosen one stays lit.
            .modifier(SidebarLight(isSelected: isSelected, isHovered: isHovered, radius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
        .avatarsFollowPointer()
    }
}

/// A group chat's row in the sidebar: its faces gathered where a bot's face is.
public struct GroupRow: View {
    let name: String
    let looks: [AvatarLook]
    let preview: String
    var isWaiting = false
    let isUnread: Bool
    let isSelected: Bool
    var metrics = SidebarMetrics.desktop
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    public init(name: String, looks: [AvatarLook], preview: String, isWaiting: Bool = false, isUnread: Bool, isSelected: Bool, metrics: SidebarMetrics = .desktop, select: @escaping () -> Void) {
        (self.name, self.looks, self.preview, self.isWaiting) = (name, looks, preview, isWaiting)
        (self.isUnread, self.isSelected, self.metrics, self.select) = (isUnread, isSelected, metrics, select)
    }

    public var body: some View {
        let theme = Theme(scheme)
        Button(action: select) {
            HStack(spacing: 9) {
                // The faces sit where a bot's face does, so groups line up with the bots.
                // Lit rows sit on the surface colour, the rest on the sidebar's.
                GroupCluster(looks: looks, ground: isSelected ? theme.surface : theme.sidebar, side: metrics.face + 4)
                    .frame(width: metrics.face + 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: name)
                        .font(.system(size: metrics.title, weight: .medium))
                        .foregroundStyle(theme.text)
                    if !preview.isEmpty {
                        Text(verbatim: preview)
                            .font(.system(size: metrics.preview))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if isUnread {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                        .accessibilityLabel("Unread")
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, 10)
            .frame(height: metrics.rowHeight)
            .modifier(SidebarLight(isSelected: isSelected, isHovered: isHovered, radius: 10))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(name), group chat\(isUnread ? isWaiting ? ", waiting for you" : ", unread" : "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A regular chat's row in the sidebar: its title, and its preview where that says more.
public struct ChatRow: View {
    let title: String
    /// Nil where it only says the title again.
    let preview: String?
    var waiting: String?
    let isUnread: Bool
    let isWorking: Bool
    let isSelected: Bool
    var metrics = SidebarMetrics.desktop
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    public init(title: String, preview: String?, waiting: String? = nil, isUnread: Bool, isWorking: Bool, isSelected: Bool, metrics: SidebarMetrics = .desktop, select: @escaping () -> Void) {
        (self.title, self.preview, self.waiting, self.isUnread) = (title, preview, waiting, isUnread)
        (self.isWorking, self.isSelected, self.metrics, self.select) = (isWorking, isSelected, metrics, select)
    }

    public var body: some View {
        let theme = Theme(scheme)
        Button(action: select) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title)
                        .font(.system(size: metrics.chatTitle, weight: .medium))
                        .foregroundStyle(theme.text)
                    if let preview {
                        Text(verbatim: preview)
                            .font(.system(size: metrics.chatPreview))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if isUnread {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                        .padding(.trailing, 4)
                        .accessibilityLabel(waiting == nil ? "Unread" : "Waiting for you")
                } else if isWorking && waiting == nil {
                    ProgressView()
                        .controlSize(.mini)
                        .padding(.trailing, 2)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: metrics.chatRowHeight)
            .modifier(SidebarLight(isSelected: isSelected, isHovered: isHovered, radius: 10))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A section's name in the sidebar.
public struct SidebarHeading: View {
    let title: String
    var metrics = SidebarMetrics.desktop
    @Environment(\.colorScheme) private var scheme

    public init(_ title: String, metrics: SidebarMetrics = .desktop) {
        (self.title, self.metrics) = (title, metrics)
    }

    public var body: some View {
        Text(title)
            .font(.system(size: metrics.heading, weight: .medium))
            .foregroundStyle(Theme(scheme).secondaryText)
    }
}

/// Where the bots live: the gateway's mark, which leads to Settings.
public struct GatewayBadge: View {
    /// On a card the disc is a step off the card, as it is a step off the sidebar there.
    var isOnCard = false
    var metrics = SidebarMetrics.desktop
    @Environment(\.colorScheme) private var scheme

    public init(isOnCard: Bool = false, metrics: SidebarMetrics = .desktop) {
        (self.isOnCard, self.metrics) = (isOnCard, metrics)
    }

    public var body: some View {
        let theme = Theme(scheme)
        Image(systemName: "server.rack")
            .font(.system(size: metrics.badge > 34 ? 14 : 13))
            .foregroundStyle(theme.secondaryText)
            .frame(width: metrics.badge, height: metrics.badge)
            .background(isOnCard ? theme.raised : theme.surface, in: Circle())
    }
}

/// Where the bots live, the way into settings, and the Bots/Chats mode switcher.
public struct SidebarFooter<Toggle: View>: View {
    let gateway: String?
    var metrics = SidebarMetrics.desktop
    let openSettings: () -> Void
    @ViewBuilder let toggle: () -> Toggle
    @Environment(\.colorScheme) private var scheme

    public init(gateway: String?, metrics: SidebarMetrics = .desktop, openSettings: @escaping () -> Void, @ViewBuilder toggle: @escaping () -> Toggle) {
        (self.gateway, self.metrics, self.openSettings, self.toggle) = (gateway, metrics, openSettings, toggle)
    }

    public var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 4) {
            WhenHovered { isHovered in
                Button(action: openSettings) {
                    HStack(spacing: 10) {
                        GatewayBadge(metrics: metrics)
                        Text(gateway ?? "Settings")
                            .font(.system(size: metrics.title))
                            .foregroundStyle(theme.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 46, maxHeight: 46)
                    // Lit under the pointer as the rows above it are.
                    .background(theme.surface.opacity(isHovered ? 0.55 : 0), in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(gateway.map { "Settings, gateway \($0)" } ?? "Settings")
            .help("Settings")

            toggle()
        }
        .padding(.horizontal, 8)
        .frame(height: 58)
    }
}

/// Compact two-icon capsule switching between dedicated Bots and regular Chats. The mode
/// not showing carries the blue dot when something in it wants the person.
public struct ModeIconsToggle: View {
    let showsBots: Bool
    let botsNeedAttention: Bool
    let chatsNeedAttention: Bool
    var metrics = SidebarMetrics.desktop
    let choose: (_ bots: Bool) -> Void
    @Environment(\.colorScheme) private var scheme

    public init(showsBots: Bool, botsNeedAttention: Bool, chatsNeedAttention: Bool, metrics: SidebarMetrics = .desktop, choose: @escaping (_ bots: Bool) -> Void) {
        (self.showsBots, self.botsNeedAttention, self.chatsNeedAttention) = (showsBots, botsNeedAttention, chatsNeedAttention)
        (self.metrics, self.choose) = (metrics, choose)
    }

    public var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 2) {
            button(bots: true, needsAttention: !showsBots && botsNeedAttention, theme)
            button(bots: false, needsAttention: showsBots && chatsNeedAttention, theme)
        }
        .padding(2)
        .background(theme.control, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.hairline))
    }

    private func button(bots: Bool, needsAttention: Bool, _ theme: Theme) -> some View {
        let isSelected = showsBots == bots
        let label = bots ? "Bots" : "Chats"
        return WhenHovered { isHovered in
            Button { choose(bots) } label: {
                Group {
                    if bots {
                        BotsModeGlyph(size: metrics.modeGlyph, lineWidth: isSelected ? 1.75 : 1.55)
                    } else {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: metrics.modeGlyph - 1.5, weight: isSelected ? .semibold : .regular))
                    }
                }
                .foregroundStyle(isSelected || isHovered ? theme.text : theme.secondaryText)
                .frame(width: metrics.modeButton.width, height: metrics.modeButton.height)
                .background(isSelected ? theme.chosen : (isHovered ? theme.hover : .clear), in: Capsule())
                .overlay(alignment: .topTrailing) {
                    if needsAttention {
                        Circle().fill(theme.unread).frame(width: 6, height: 6)
                            .offset(x: metrics.modeButton.width > 30 ? -7 : -4, y: metrics.modeButton.width > 30 ? 6 : 4)
                    }
                }
                .contentShape(Capsule())
            }
        }
        .buttonStyle(.plain)
        .help(isSelected ? label : "Switch to \(label) (⌃⇥)")
        .accessibilityLabel(needsAttention ? "\(label), unread" : label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension View {
    /// Puts a symbol's weight in the middle of a round button. New Chat's pencil, by its own
    /// metrics, sits low and a little to the right.
    public func centred(symbol: String, size: CGFloat) -> some View {
        let isOff = symbol == "square.and.pencil"
        return offset(x: isOff ? size * -0.028 : 0, y: isOff ? size * -0.068 : 0)
    }
}
