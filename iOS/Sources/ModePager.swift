import HermesBotCore
import HermesBotUI
import SwiftUI

/// Spaces lives alongside the two conversation lists on the phone. It has
/// no chat selection or persisted mode of its own.
@MainActor @Observable
final class ModeTurn {
    enum Page: Int { case spaces, bots, chats }
    var progress: CGFloat = 1
    var showsSpaces = false
    var nearest: Page { Page(rawValue: Int(progress.rounded())) ?? .bots }

    func selected(_ roster: RosterModel) -> Page {
        roster.appMode == .chats ? .chats : (showsSpaces ? .spaces : .bots)
    }

    func select(_ page: Page, on roster: RosterModel) {
        showsSpaces = page == .spaces
        roster.appMode = page == .chats ? .chats : .bots
    }
}

struct ModePager<Spaces: View, Bots: View, Chats: View>: View {
    let roster: RosterModel
    let turn: ModeTurn
    /// The gateway lists chats: without them there is nothing to turn to.
    let hasChats: Bool
    /// The lists are what is on screen, with no chat over them.
    let isOnScreen: Bool
    @ViewBuilder let spaces: Spaces
    @ViewBuilder let bots: Bots
    @ViewBuilder let chats: Chats

    @State private var position: ScrollPosition
    /// A finger is turning the pages, or has just let go of them. The scroll's own changes
    /// (the window's width, a page gone) turn nothing.
    @State private var isTurning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(roster: RosterModel, turn: ModeTurn, hasChats: Bool, isOnScreen: Bool, @ViewBuilder spaces: () -> Spaces, @ViewBuilder bots: () -> Bots, @ViewBuilder chats: () -> Chats) {
        self.roster = roster
        self.turn = turn
        self.hasChats = hasChats
        self.isOnScreen = isOnScreen
        self.spaces = spaces()
        self.bots = bots()
        self.chats = chats()
        _position = State(initialValue: ScrollPosition(id: turn.selected(roster)))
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
                HStack(spacing: 0) {
                    spaces
                        .underListBars(insets, foot: true)
                        .frame(width: size.width, height: size.height)
                        .accessibilityHidden(turn.selected(roster) != .spaces)
                        .id(ModeTurn.Page.spaces)
                    bots
                        .underListBars(insets, foot: true)
                        .frame(width: size.width, height: size.height)
                        .accessibilityHidden(turn.selected(roster) != .bots)
                        .id(ModeTurn.Page.bots)
                    if hasChats || roster.appMode == .chats {
                        chats
                            .underListBars(insets, foot: true)
                            .frame(width: size.width, height: size.height)
                            .accessibilityHidden(roster.appMode != .chats)
                            .id(ModeTurn.Page.chats)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition($position)
            .scrollIndicators(.hidden)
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
                    if turn.nearest != turn.selected(roster) { position.scrollTo(id: turn.selected(roster)) }
                default: isTurning = false
                }
            }
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, scroll in turned(scroll) }
            // Turned on its side or folded: the scroll would stay where it was, between pages.
            .onChange(of: size) { settle() }
        }
        .onChange(of: turn.selected(roster)) {
            guard !isTurning || turn.nearest != turn.selected(roster) else { return }
            // By the pill or another way in: the finger's turn, if one was settling, is over.
            isTurning = false
            withAnimation(reduceMotion || !isOnScreen ? nil : .snappy(duration: 0.3)) { position.scrollTo(id: turn.selected(roster)) }
        }
        // The first time, and back from a chat, under which the mode may have changed.
        .onAppear {
            turn.progress = CGFloat(turn.selected(roster).rawValue)
            settle()
        }
    }

    /// At the mode's page at once, whatever was turning.
    private func settle() {
        isTurning = false
        position.scrollTo(id: turn.selected(roster))
    }

    /// The pages have moved. A finger turns the mode with them, but not under a chat opened
    /// meanwhile (a notification tapped), whose mode is the one to keep.
    private func turned(_ scroll: ScrollGeometry) {
        guard scroll.containerSize.width > 0 else { return }
        turn.progress = min(max(scroll.contentOffset.x / scroll.containerSize.width, 0), hasChats || roster.appMode == .chats ? 2 : 1)
        if isTurning, isOnScreen { turn.select(turn.nearest, on: roster) }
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
