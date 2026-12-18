import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// The wide layout, on an iPad and on the iPhone Duo open: the Mac's, with the lists in a
/// sidebar, the chat beside them and details in a pane beside the chat. Anywhere narrower
/// or shorter (a phone either way up, the Duo closed, a slim iPad window) is the phone's.
enum Wide {
    /// The sidebar open and as a rail of faces, the details pane, and the column a chat
    /// keeps to, as the Mac's; the open sidebar a little wider for its larger rows.
    static let sidebar: CGFloat = 280
    static let rail: CGFloat = 88
    static let details: CGFloat = 300
    static let column: CGFloat = 960
    static let bubble: CGFloat = 560

    /// Search's palette is over the window, which is drawn there and not presented.
    @MainActor static var paletteIsOpen = false

    /// Something is over the window: the palette, or a sheet, an alert or a picker.
    @MainActor
    static var isPresentedOver: Bool { paletteIsOpen || presentsAnything }

    /// A sheet, an alert or a picker is.
    @MainActor
    static var presentsAnything: Bool {
        UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.keyWindow?.rootViewController?.presentsAnything == true }
    }

    /// Slides the pane or the sidebar, when the person asks for one or the other.
    @MainActor
    static func slide(_ seconds: Double, _ change: () -> Void) {
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeOut(duration: seconds), change)
    }

    /// How the sidebar shows.
    enum Sidebar: Equatable {
        case open, rail, hidden

        var width: CGFloat {
            switch self {
            case .open: Wide.sidebar
            case .rail: Wide.rail
            case .hidden: 0
            }
        }
    }

    /// How the sidebar shows in a window this wide: as chosen, unless the details pane would
    /// leave the chat too little room. Then the bots give way to their rail, and the rail, or
    /// the chats' sidebar, which has none, is put away.
    static func sidebar(chosen: Sidebar, in width: CGFloat, showsDetails: Bool, hasRail: Bool) -> Sidebar {
        guard showsDetails else { return chosen }
        let left = width - details
        if chosen == .open, left - sidebar >= 360 { return .open }
        if chosen != .hidden, hasRail, left - rail >= 320 { return .rail }
        return .hidden
    }
}

extension EnvironmentValues {
    /// The wide layout is showing.
    @Entry var isWide = false
    /// Closes the pane of details beside the chat. Nil where details are a screen of their own.
    @Entry var closePane: (() -> Void)? = nil
    /// The sidebar, put away in the wide layout: what brings it back and the chat's bar shows
    /// for it. Nil while it shows, and on a phone.
    @Entry var hiddenSidebar: HiddenSidebar? = nil
}

struct HiddenSidebar {
    /// Something in the sidebar wants the person.
    let hasNews: Bool
    let show: () -> Void
    /// In Chats, as the Mac has it there.
    let newChat: (() -> Void)?
}

/// The bar over the top of a chat: on a phone Back at the left, the chat's own control at
/// the right and its name in the middle (`ChatHeader`). In the wide
/// layout there is nothing to go back to; the name is in the middle, as on the Mac, after
/// what brings a hidden sidebar back.
struct ChatBar<Name: View, Trailing: View>: View {
    let back: () -> Void
    @ViewBuilder let name: Name
    @ViewBuilder let trailing: Trailing
    @Environment(\.isWide) private var isWide
    @Environment(\.hiddenSidebar) private var hiddenSidebar

    var body: some View {
        // Liquid Glass, as the reference's are, in one container so the glass is drawn as
        // one set. What scrolls up under it goes into the system's scroll edge effect: the
        // chat holds this as its bar (`safeAreaBar`).
        GlassEffectContainer {
            if isWide {
                CentredBar {
                    HStack(spacing: 8) {
                        if let hiddenSidebar { HiddenSidebarButtons(sidebar: hiddenSidebar) }
                    }
                    // Three parts always, a new chat's name being nothing at all.
                    HStack(spacing: 0) { name }
                    HStack(spacing: 8) { trailing }
                }
            } else {
                // Back and the chat's own control on one line, the name in the middle between
                // them, whatever their widths: it places itself on their line (`ChatHeader`).
                ZStack(alignment: .top) {
                    HStack(spacing: 8) {
                        RoundButton(symbol: "chevron.left", label: "Back", action: back)
                        Spacer(minLength: 0)
                        trailing
                    }
                    .padding(.top, ChatHeader.line - 22)
                    HStack(spacing: 0) { name }
                        .padding(.horizontal, 44 + 8)
                }
            }
        }
        .environment(\.glassControls, true)
        .padding(.horizontal, 16)
        .clearOfWindowButtons()
        .padding(.top, isWide ? 6 : 0)
        .padding(.bottom, isWide ? 12 : 10)
    }
}

/// What brings a hidden sidebar back, floating at the chat's top left as on the Mac.
struct HiddenSidebarButtons: View {
    let sidebar: HiddenSidebar
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RoundButton(symbol: "sidebar.left", label: "Show Sidebar", action: sidebar.show)
            .overlay(alignment: .topTrailing) {
                if sidebar.hasNews {
                    Circle().fill(Theme(scheme).unread).frame(width: 8, height: 8)
                        .offset(x: -2, y: 2)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityValue(sidebar.hasNews ? "Unread" : "")
        if let newChat = sidebar.newChat {
            RoundButton(symbol: "square.and.pencil", label: "New Chat", action: newChat)
        }
    }
}

/// Three parts of a bar: one at each end and one in its middle, which moves off the middle
/// only as far as the ends need, and gives up width when there is too little.
struct CentredBar: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let width = proposal.width ?? sizes.map(\.width).reduce(0, +)
        return CGSize(width: width, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        guard subviews.count == 3 else { return }
        let leading = subviews[0].sizeThatFits(.unspecified), trailing = subviews[2].sizeThatFits(.unspecified)
        let from = bounds.minX + (leading.width > 0 ? leading.width + spacing : 0)
        let to = bounds.maxX - (trailing.width > 0 ? trailing.width + spacing : 0)
        let middle = subviews[1].sizeThatFits(ProposedViewSize(width: max(0, to - from), height: nil))
        let x = min(max(bounds.midX, from + middle.width / 2), to - middle.width / 2)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: x, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(middle))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

/// How details are left: Back at the left of their own screen, a cross at the right of the
/// pane beside the chat.
struct DetailsBack: View {
    let action: () -> Void
    @Environment(\.closePane) private var closePane
    @Environment(\.isWide) private var isWide
    @Environment(\.isEnabled) private var isEnabled
    @Environment(DetailsAsk.self) private var asks

    var body: some View {
        if closePane == nil {
            RoundButton(symbol: "chevron.left", label: "Back", action: action)
                // Nor is there a swipe back while Back cannot be had.
                .navigationBarBackButtonHidden(!isEnabled)
                // Unfolded with details over the chat: they go beside it. Not while what they
                // are of is being deleted, so a refusal is still said on them.
                .onChange(of: isWide, initial: true) {
                    guard isWide, isEnabled else { return }
                    action()
                    asks.paneOpen = true
                }
                .onChange(of: asks.closes) { if isEnabled { action() } }
        }
    }
}

struct DetailsClose: View {
    @Environment(\.closePane) private var closePane

    var body: some View {
        if let closePane { RoundButton(symbol: "xmark", label: "Close", action: closePane) }
    }
}

extension View {
    /// Keeps a bar clear of the window's own buttons, which sit in the top left corner of an
    /// iPad window that does not fill the screen.
    @ViewBuilder
    func clearOfWindowButtons(_ edge: Edge.Set = .leading) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            containerCornerOffset(edge, sizeToFit: true)
        } else {
            self
        }
    }

    /// Asks before something is deleted, as each layout does: from the foot of a phone's
    /// screen, and in the middle of the wide layout, where the system would make the same
    /// question a balloon with no Cancel.
    func confirmsDelete<Item>(_ item: Binding<Item?>, title: @escaping (Item) -> String, message: String, delete: @escaping (Item) -> Void) -> some View {
        modifier(ConfirmsDelete(item: item, title: title, message: message, delete: delete))
    }

    func confirmsDelete(isPresented: Binding<Bool>, title: String, message: String, delete: @escaping () -> Void) -> some View {
        confirmsDelete(
            Binding<Bool?>(get: { isPresented.wrappedValue ? true : nil }, set: { isPresented.wrappedValue = $0 != nil }),
            title: { _ in title }, message: message) { _ in delete() }
    }

    /// A chat's column, in the middle of a wide window; its sides are the room at each edge.
    func chatColumn() -> some View { modifier(ChatColumn()) }

    /// No wider than a bubble on the wide layout, however wide the chat.
    func bubbleWidth(_ edge: HorizontalAlignment = .leading) -> some View { modifier(BubbleWidth(edge: edge)) }
}

private struct ConfirmsDelete<Item>: ViewModifier {
    @Binding var item: Item?
    let title: (Item) -> String
    let message: String
    let delete: (Item) -> Void
    @Environment(\.isWide) private var isWide

    private func asks(_ here: Bool) -> Binding<Bool> {
        Binding(get: { here && item != nil }, set: { if here, !$0 { item = nil } })
    }

    func body(content: Content) -> some View {
        let title = item.map(title) ?? ""
        content
            .confirmationDialog(title, isPresented: asks(!isWide), titleVisibility: .visible, presenting: item) { item in
                Button("Delete", role: .destructive) { delete(item) }
            } message: { _ in
                Text(message)
            }
            .alert(title, isPresented: asks(isWide), presenting: item) { item in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { delete(item) }
            } message: { _ in
                Text(message)
            }
            // Folded or unfolded: one question going as the other comes could leave neither.
            .onChange(of: isWide) { item = nil }
    }
}

private struct ChatColumn: ViewModifier {
    @Environment(\.isWide) private var isWide

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, isWide ? 24 : 16)
            .frame(maxWidth: isWide ? Wide.column : .infinity)
            .frame(maxWidth: .infinity)
    }
}

private struct BubbleWidth: ViewModifier {
    let edge: HorizontalAlignment
    @Environment(\.isWide) private var isWide

    func body(content: Content) -> some View {
        let alignment = Alignment(horizontal: edge, vertical: .center)
        content
            .frame(maxWidth: isWide ? Wide.bubble : .infinity, alignment: alignment)
            .frame(maxWidth: .infinity, alignment: alignment)
    }
}
