@testable import HermesBotCore
import SwiftUI
import Testing
import UIKit
@testable import Hermes_Bot

/// The lists' one stack, in a window of its own, against a gateway with two group chats.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct StackTests {
    private nonisolated static func room(_ id: String) -> String { #"{"room_id":"\#(id)","name":"Weekend","latest_seq":1,"members":[{"member_id":"garden","profile":"garden","handle":"garden"},{"member_id":"trips","profile":"trips","handle":"trips"}]}"# }

    private nonisolated static func answer(_ id: Int, _ method: String) -> [String] {
        let result: String? = switch method {
        case "profiles.list": #"{"profiles":[{"name":"default"},{"name":"garden"},{"name":"trips"},{"name":"attic"}]}"#
        case "groups.capabilities": #"{"driver":true,"methods":["groups.list","groups.log","groups.send","groups.create"]}"#
        case "groups.list": #"{"rooms":[\#(room("one")),\#(room("two"))],"next_offset":null}"#
        case "groups.state": #"{"room":null,"driver_status":{},"change_events":true}"#
        case "groups.log": #"{"events":[],"has_more":false}"#
        default: nil
        }
        guard let result else { return [#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32601,"message":"unknown method"}}"#] }
        return [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#]
    }

    private func soon(_ what: String, _ isSo: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(15)
        while !isSo() {
            try #require(Date.now < deadline, "Still waiting: \(what)")
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func stack(under controller: UIViewController?) -> UINavigationController? {
        guard let controller else { return nil }
        if let found = controller as? UINavigationController { return found }
        return controller.children.lazy.compactMap { stack(under: $0) }.first
    }

    private func text(under view: UIView?) -> UITextView? {
        guard let view else { return nil }
        if let found = view as? UITextView { return found }
        return view.subviews.lazy.compactMap { text(under: $0) }.first
    }

    /// The lists on screen, once the groups have come.
    private func withLists(_ check: (RosterModel, UINavigationController) async throws -> Void) async throws {
        let (gateway, endpoint) = try await FakeGateway.start(respond: { Self.answer($0, $1) })
        defer { gateway.stop() }
        let suite = "StackTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (endpoint.baseURL.absoluteString, "demo"), modeDefaults: defaults)
        // Not waited for: it also asks over HTTP, which this gateway does not answer.
        Task { await roster.load() }
        try await soon("the groups are listed") { roster.phase == .loaded && roster.groups.count == 2 }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RosterScreen(roster: roster))
        window.makeKeyAndVisible()
        // Hidden hosting controllers can still consume another test's notification.
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await soon("the list is on screen") { stack(under: window.rootViewController)?.viewControllers.count == 1 }
        try await check(roster, try #require(stack(under: window.rootViewController)))
    }

    /// Each chat has a screen of its own, also one that takes another's place on the stack:
    /// what a screen keeps (its NEW line, its find) is its chat's.
    @Test func aGroupShownInAnothersPlaceHasAScreenOfItsOwn() async throws {
        try await withLists { roster, stack in
            roster.show(roster.groups[0])
            try await soon("the first is on screen") { text(under: stack.topViewController?.view) != nil }
            let first = try #require(text(under: stack.topViewController?.view))
            roster.show(roster.groups[1])
            try await soon("the second has a message box of its own") { text(under: stack.topViewController?.view).map { $0 !== first } == true }
        }
    }

    /// Back from a group gets out to the list and stays there. The list came back while the
    /// group still counted as the one showing, and a list that shows that group as it appears
    /// puts it straight back.
    @Test func backFromAGroupJustShownStaysOnTheList() async throws {
        try await withLists { roster, stack in
            let group = try #require(roster.groups.first)
            for _ in 0..<2 {
                // As a group just made is shown.
                roster.show(group)
                try await soon("the group is on screen") { stack.viewControllers.count == 2 && stack.transitionCoordinator == nil }
                stack.popViewController(animated: true)
                try await soon("the list is back") { stack.viewControllers.count == 1 && stack.transitionCoordinator == nil }
                // Time enough to be put back in.
                try await Task.sleep(for: .seconds(1))
                #expect(stack.viewControllers.count == 1)
                #expect(roster.showingGroup == nil)
            }
        }
    }

    // MARK: Spaces, Bots and Chats, side by side

    private func pages(under view: UIView?) -> UIScrollView? {
        guard let view else { return nil }
        if let found = view as? UIScrollView, found.isPagingEnabled { return found }
        return view.subviews.lazy.compactMap { pages(under: $0) }.first
    }

    /// Which page is in sight: 0 for Spaces, 1 for Bots, 2 for Chats.
    private func page(_ pages: UIScrollView) -> CGFloat { pages.contentOffset.x / pages.bounds.width }

    @Test func theModeTurnsThePagesAndLeavesTheStackAlone() async throws {
        try await withLists { roster, stack in
            roster.regularState.phase = .loaded
            try await soon("all three pages are there") { pages(under: stack.view).map { $0.contentSize.width == $0.bounds.width * 3 } == true }
            let pages = try #require(pages(under: stack.view))
            #expect(pages.isScrollEnabled)
            #expect(page(pages) == 1)
            for mode in [AppMode.chats, .bots, .chats] {
                roster.appMode = mode
                try await soon("\(mode) is in sight") { page(pages) == (mode == .chats ? 2 : 1) }
                #expect(roster.appMode == mode)
                #expect(stack.viewControllers.count == 1)
            }
            // A window of another width, as one turned on its side, keeps the page.
            let window = try #require(stack.view.window)
            for change in [-40.0, 40] {
                window.frame.size.width += change
                try await soon("the pages are as wide as the window") { pages.contentSize.width == window.frame.width * 3 }
                try await soon("Chats is in sight") { page(pages) == 2 }
            }
            #expect(roster.appMode == .chats)
        }
    }

    /// A finger's turn, as the scroll tells of one: the mode is the page more in sight, and
    /// the stack is left alone.
    @Test func theModeFollowsAFingerTurningThePages() async throws {
        try await withLists { roster, stack in
            roster.regularState.phase = .loaded
            try await soon("all three pages are there") { pages(under: stack.view).map { $0.contentSize.width == $0.bounds.width * 3 } == true }
            let pages = try #require(pages(under: stack.view))
            pages.delegate?.scrollViewWillBeginDragging?(pages)
            for (turned, mode) in [(0.0, AppMode.bots), (1.4, .bots), (1.6, .chats), (1.3, .bots), (2, .chats)] {
                pages.contentOffset.x = pages.bounds.width * turned
                try await soon("\(turned) is \(mode)") { roster.appMode == mode }
                try await Task.sleep(for: .milliseconds(50))
                #expect(roster.appMode == mode)
                #expect(stack.viewControllers.count == 1)
            }
            pages.delegate?.scrollViewDidEndDragging?(pages, willDecelerate: false)
            try await Task.sleep(for: .milliseconds(200))
            #expect(roster.appMode == .chats)
            #expect(!roster.isLookedAt)
        }
    }

    /// A chat of the other mode, opened over the lists: its mode's page is there on Back.
    @Test func theListComeBackToIsOfTheModeOfTheChatLeft() async throws {
        try await withLists { roster, stack in
            roster.regularState.phase = .loaded
            roster.appMode = .chats
            try await soon("Chats is in sight") { pages(under: stack.view).map { page($0) } == 2 }
            roster.show(try #require(roster.groups.first))
            try await soon("the group is on screen") { stack.viewControllers.count == 2 && stack.transitionCoordinator == nil }
            stack.popViewController(animated: true)
            try await soon("Bots is in sight") { stack.viewControllers.count == 1 && pages(under: stack.view).map { page($0) } == 1 }
            #expect(roster.appMode == .bots)
        }
    }

    /// A bot's notification tapped over Chats: its chat, and Bots under it. A bot no gateway
    /// the app around these tests is connected to would have, or its own lists take the tap.
    @Test func aBotsNotificationTappedOverChatsTurnsToBots() async throws {
        try await withLists { roster, stack in
            roster.regularState.phase = .loaded
            roster.appMode = .chats
            try await soon("Chats is in sight") { pages(under: stack.view).map { page($0) } == 2 }
            #expect(!roster.isLookedAt)
            PhoneNotifications.shared.tapped = .bot("attic")
            defer { PhoneNotifications.shared.tapped = nil }
            try await soon("the bot's chat is on screen") { stack.viewControllers.count == 2 && stack.transitionCoordinator == nil }
            #expect(roster.appMode == .bots)
            #expect(roster.selectedID == "attic")
            stack.popViewController(animated: true)
            try await soon("Bots is in sight") { stack.viewControllers.count == 1 && pages(under: stack.view).map { page($0) } == 1 }
        }
    }

    @Test func spacesRemainAvailableWithoutChats() async throws {
        try await withLists { roster, stack in
            roster.regularState.phase = .unsupported
            try await soon("Only Spaces and Bots are available") {
                pages(under: stack.view).map { $0.isScrollEnabled && $0.contentSize.width == $0.bounds.width * 2 && page($0) == 1 } == true
            }
        }
    }

    // MARK: The swipe back

    /// Whether the stack's two swipes back, from the edge and from its content, would begin:
    /// each as UIKit asks of its delegate, which must not pass on what UIKit's own answers
    /// for a hidden bar.
    private func swipesBack(_ stack: UINavigationController) -> [Bool] {
        [stack.interactivePopGestureRecognizer, stack.interactiveContentPopGestureRecognizer].map { swipe in
            guard let swipe, let delegate = swipe.delegate as? BackSwipe.Delegate, let system = delegate.system else { return false }
            let refusal = NSSelectorFromString(BackSwipe.Delegate.refusal)
            #expect(system.responds(to: refusal), "UIKit asks this under another name now")
            #expect(!delegate.responds(to: refusal))
            #expect(delegate.responds(to: NSSelectorFromString("gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:")))
            return swipe.isEnabled && delegate.gestureRecognizer(swipe, shouldReceive: UIEvent())
                && delegate.gestureRecognizer(swipe, shouldReceive: UITouch()) && delegate.gestureRecognizerShouldBegin(swipe)
        }
    }

    /// Back from a chat, however often, and never from the lists, where the stack would freeze.
    @Test func aChatCanBeSwipedBackFromAndTheListsCannot() async throws {
        try await withLists { roster, stack in
            #expect(stack.isNavigationBarHidden)
            for group in roster.groups {
                #expect(swipesBack(stack) == [false, false])
                roster.show(group)
                try await soon("the group is on screen") { stack.viewControllers.count == 2 && stack.transitionCoordinator == nil }
                #expect(swipesBack(stack) == [true, true])
                stack.popViewController(animated: true)
                #expect(swipesBack(stack) == [false, false])
                try await soon("the list is back") { stack.viewControllers.count == 1 && stack.transitionCoordinator == nil }
            }
        }
    }

    /// Beside the sidebar there is nothing to go back to; folded again there is.
    @Test func aChatBesideTheSidebarCannotBeSwipedBackFrom() async throws {
        try await withLists { roster, stack in
            roster.show(try #require(roster.groups.first))
            try await soon("the group is on screen") { stack.viewControllers.count == 2 && stack.transitionCoordinator == nil }
            let window = try #require(stack.view.window)
            for _ in 0..<2 {
                #expect(swipesBack(stack) == [true, true])
                window.traitOverrides.horizontalSizeClass = .regular
                window.traitOverrides.verticalSizeClass = .regular
                try await soon("the window is wide") { swipesBack(stack) == [false, false] }
                #expect(stack.viewControllers.count == 2)
                window.traitOverrides.horizontalSizeClass = .compact
                try await soon("the window is narrow") { swipesBack(stack) == [true, true] }
            }
        }
    }

    @MainActor @Observable
    final class Going { var isGoing = false }

    /// A screen of details on a stack, by itself.
    private struct Details: View {
        let going: Going
        @State private var path = [1]

        var body: some View {
            NavigationStack(path: $path) {
                Color.clear.toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: Int.self) { _ in
                        ScrollView {}
                            .background(BackSwipe())
                            .overlay(alignment: .top) { HStack { DetailsBack {}.disabled(going.isGoing) } }
                            .toolbar(.hidden, for: .navigationBar)
                    }
            }
            .environment(DetailsAsk())
        }
    }

    /// Details of what is being deleted keep their Back from being used, and the swipe too.
    @Test func detailsThatCannotBeLeftCannotBeSwipedBackFrom() async throws {
        let going = Going()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Details(going: going))
        window.makeKeyAndVisible()
        // Hidden hosting controllers can still consume another test's notification.
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await soon("the details are on screen") { stack(under: window.rootViewController)?.viewControllers.count == 2 }
        let stack = try #require(stack(under: window.rootViewController))
        try await soon("they can be left") { swipesBack(stack) == [true, true] }
        going.isGoing = true
        try await soon("they cannot be left") { swipesBack(stack) == [false, false] }
        going.isGoing = false
        try await soon("they can be again") { swipesBack(stack) == [true, true] }
    }
}
