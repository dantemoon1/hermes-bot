import HermesBotCore
import HermesBotUI
import SwiftUI

/// How far the lists are turned from Bots (0) to Chats (1): between the two while a finger
/// or the pill is turning them.
@MainActor @Observable
final class ModeTurn {
    var progress: CGFloat = 0
    var nearest: AppMode { progress < 0.5 ? .bots : .chats }
}

/// A phone's two lists as pages side by side, Bots and then Chats, turned by a sideways
/// swipe anywhere on either or by the pill at their foot. The mode is the page in sight, or
/// the one more in sight of two. Both stay built, so each keeps its place; neither asks the
/// gateway for anything by being here, or counts as looked at.
struct ModePager<Bots: View, Chats: View>: View {
    let roster: RosterModel
    let turn: ModeTurn
    /// The gateway lists chats: without them there is nothing to turn to.
    let hasChats: Bool
    /// The lists are what is on screen, with no chat over them.
    let isOnScreen: Bool
    @ViewBuilder let bots: Bots
    @ViewBuilder let chats: Chats

    @State private var position: ScrollPosition
    /// A finger is turning the pages, or has just let go of them. The scroll's own changes
    /// (the window's width, a page gone) turn nothing.
    @State private var isTurning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(roster: RosterModel, turn: ModeTurn, hasChats: Bool, isOnScreen: Bool, @ViewBuilder bots: () -> Bots, @ViewBuilder chats: () -> Chats) {
        self.roster = roster
        self.turn = turn
        self.hasChats = hasChats
        self.isOnScreen = isOnScreen
        self.bots = bots()
        self.chats = chats()
        _position = State(initialValue: ScrollPosition(id: roster.appMode))
    }

    var body: some View {
        GeometryReader { room in
            let insets = room.safeAreaInsets
            // As large as the window, so a page is a whole screen of it and the lists run
            // under the bars; each then keeps its rows clear of them.
            let size = CGSize(
                width: room.size.width + insets.leading + insets.trailing,
                height: room.size.height + insets.top + insets.bottom)
            ScrollView(.horizontal) {
                // The pill is at the foot wherever there are two pages.
                let foot = hasChats || roster.appMode == .chats
                HStack(spacing: 0) {
                    bots
                        .underListBars(insets, foot: foot)
                        .frame(width: size.width, height: size.height)
                        .accessibilityHidden(roster.appMode != .bots)
                        .id(AppMode.bots)
                    if hasChats || roster.appMode == .chats {
                        chats
                            .underListBars(insets, foot: foot)
                            .frame(width: size.width, height: size.height)
                            .accessibilityHidden(roster.appMode != .chats)
                            .id(AppMode.chats)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition($position)
            .scrollIndicators(.hidden)
            .scrollDisabled(!hasChats)
            // The pages turn sideways under nothing: the edge effects are the lists' own.
            .scrollEdgeEffectHidden(true, for: .all)
            .ignoresSafeArea()
            .onScrollPhaseChange { _, phase, context in
                switch phase {
                case .interacting, .decelerating: isTurning = true
                case .idle where isTurning:
                    turned(context.geometry)
                    isTurning = false
                    // Where it did not count, back to the page of the mode kept.
                    if turn.nearest != roster.appMode { position.scrollTo(id: roster.appMode) }
                default: isTurning = false
                }
            }
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, scroll in turned(scroll) }
            // Turned on its side or folded: the scroll would stay where it was, between pages.
            .onChange(of: size) { settle() }
        }
        .onChange(of: roster.appMode) {
            guard !isTurning || turn.nearest != roster.appMode else { return }
            // By the pill or another way in: the finger's turn, if one was settling, is over.
            isTurning = false
            withAnimation(reduceMotion || !isOnScreen ? nil : .snappy(duration: 0.3)) { position.scrollTo(id: roster.appMode) }
        }
        // The first time, and back from a chat, under which the mode may have changed.
        .onAppear {
            turn.progress = roster.appMode == .chats ? 1 : 0
            settle()
        }
    }

    /// At the mode's page at once, whatever was turning.
    private func settle() {
        isTurning = false
        position.scrollTo(id: roster.appMode)
    }

    /// The pages have moved. A finger turns the mode with them, but not under a chat opened
    /// meanwhile (a notification tapped), whose mode is the one to keep.
    private func turned(_ scroll: ScrollGeometry) {
        guard scroll.containerSize.width > 0 else { return }
        turn.progress = min(max(scroll.contentOffset.x / scroll.containerSize.width, 0), 1)
        if isTurning, isOnScreen { roster.appMode = turn.nearest }
    }
}

/// The room a phone's lists keep for the bar over their top and the Bots/Chats pill at their
/// foot, which float over both pages and stay still as they turn.
enum ListBars {
    /// The bar: its buttons and the room around them.
    static let top: CGFloat = 64
    /// The pill and the room under it.
    static let foot: CGFloat = 60
    /// Between those and the first and last rows.
    static let gap: CGFloat = 12
}

extension View {
    /// A page's room for the window's edges and for the bar and pill floating over it, held
    /// as bars of its own from the screen's edges: the bar and pill float outside the pages,
    /// over both, so these are empty, but what scrolls under them goes into the system's
    /// scroll edge effect as it does under any bar. With no pill the foot keeps only the
    /// window's edge, and nothing is blurred there.
    func underListBars(_ insets: EdgeInsets, foot: Bool) -> some View {
        safeAreaPadding(.leading, insets.leading)
            .safeAreaPadding(.trailing, insets.trailing)
            .safeAreaBar(edge: .top, spacing: 0) { Color.clear.frame(height: insets.top + ListBars.top).allowsHitTesting(false) }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: insets.bottom + (foot ? ListBars.foot : 0)).allowsHitTesting(false)
            }
            .scrollEdgeEffectHidden(false, for: foot ? .all : .top)
            .scrollEdgeEffectStyle(.soft, for: foot ? .all : .top)
    }
}
