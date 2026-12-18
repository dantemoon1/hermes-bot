import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit
import WebKit

extension EnvironmentValues {
    /// The part of the chat nothing floats over, top to bottom in `InlinePage.pane`: below
    /// the fade under the bot's name and above the message box. A page may send only while
    /// its line is wholly inside it.
    @Entry var chatClear: ClosedRange<CGFloat>? = nil
    /// Something of the app's is over the whole window (the wait for the gateway's provider
    /// answer, search's palette, a sheet): no page under it is in sight.
    @Entry var isCovered = false
}

/// A page a bot wrote and placed in its reply with `::preview{file="page.html"}`, shown
/// where it stands and as tall as what is in it, as on the Mac.
///
/// What a bot writes is not to be trusted, so the page is kept to itself (`PageKeeping`,
/// `PageKeeper`). A page that cannot be shown so is a file like any other.
struct InlinePage: View {
    let path: String
    let target: ChatTarget
    let roster: RosterModel
    /// The chat it stands in, which sends what the page asks to send, and its place there
    /// (`ChatModel.pageKey`).
    let chat: ChatModel
    let key: String
    /// The reply it stands in is finished. Until then the file may be half written, and
    /// is not fetched.
    var isSettled = true

    /// The coordinate space the chat's clear part and each page's line are measured in.
    nonisolated static let pane = "chat-pane"
    /// The most a page may weigh to be shown. Anything larger is a file.
    static let limit = 2_000_000

    @State private var isInSight = false
    @State private var page: (source: String, files: PageFiles, rules: WKContentRuleList, store: WKWebsiteDataStore)?
    @State private var showsCard = false
    @State private var why = "This page can't be shown here."
    @State private var isGone = false
    @State private var height: CGFloat?
    @State private var partMissing = false
    @State private var reading = 0
    @State private var heldHeight: CGFloat?
    @State private var heldPartMissing = false
    @State private var heldCard = false
    /// Where the line was last measured, and which line it was: a line just changed, or just
    /// opened by a tap, is not in sight until it has been measured so.
    @State private var lineAt: LinePlace?
    @State private var lineIsWhole = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.chatClear) private var chatClear
    @Environment(\.isCovered) private var isCovered

    /// The page has been laid out, and where its line is, or will be, is in the part of the
    /// chat nothing floats over. Whether anything is presented over the chat, the app is in
    /// front and the chat is the screen showing is for the keeper to ask, at the moment of
    /// sending (`Keeper.windowShows`).
    private var lineInSight: Bool {
        guard !isCovered, height != nil, let chatClear, let lineAt else { return false }
        return lineAt.shows(chat.pageLines[key], isWhole: lineIsWhole, in: chatClear)
    }

    struct LinePlace: Equatable {
        let rect: CGRect
        /// None for the room where a line will go.
        let line: ChatModel.PageLine?
        /// Opened by a tap, which makes it taller.
        let isWhole: Bool

        /// This is where that line is, as it now is, and all of it is in the clear.
        func shows(_ line: ChatModel.PageLine?, isWhole: Bool, in clear: ClosedRange<CGFloat>) -> Bool {
            self.line == line && self.isWhole == isWhole && rect.height > 0
                && rect.minY >= clear.lowerBound && rect.maxY <= clear.upperBound
        }
    }

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 6) {
            if showsCard {
                HandedFile(path: path, target: target, roster: roster, isSettled: isSettled, why: why, isGone: isGone)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack {
                        if height == nil {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(theme.codeBlock)
                                .overlay(ProgressView())
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
                                .accessibilityLabel("Loading page, \(ReplyFormat.name(of: path))")
                        }
                        if let page {
                            PageFrame(html: PageKeeping.document(page.source, scheme: scheme, fontSize: 16), files: page.files, rules: page.rules, store: page.store, sends: sends, lineInSight: lineInSight, heldAt: chat.holdsPages ? (height ?? 120) : nil) { news in
                                switch news {
                                // Held while a page's message is on its way, so no page can move
                                // the line out of sight once it has been seen to be in sight.
                                case .height(let said): if chat.holdsPages { heldHeight = said } else { height = said }
                                case .partMissing: if chat.holdsPages { heldPartMissing = true } else { partMissing = true }
                                case .ended: if chat.holdsPages { heldCard = true } else { showsCard = true }
                                }
                            }
                            .clipShape(.rect(cornerRadius: target.bot?.spacePanels.contains(where: { $0.path == path }) == true ? 14 : 0, style: .continuous))
                            .opacity(height == nil ? 0 : 1)
                        }
                    }
                    .frame(maxWidth: PageKeeping.widest)
                    .frame(height: height ?? 120)
                    if partMissing {
                        Text("Part of this page couldn't be loaded here.")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .padding(.top, 2)
            }
            if isSettled, !showsCard, height != nil, let bot = target.bot {
                KeepInSpaces(roster: roster, bot: bot, path: path)
            }
            // Where the line is, all of it however many lines it takes.
            if let line = chat.pageLines[key] {
                SentLine(line: line, theme: theme, whole: $lineIsWhole)
                    .onGeometryChange(for: LinePlace.self) { [lineIsWhole] in LinePlace(rect: $0.frame(in: .named(Self.pane)), line: line, isWhole: lineIsWhole) } action: { lineAt = $0 }
            }
        }
        // Before there is a line, the room just below where it will go.
        .overlay(alignment: .bottom) {
            if chat.pageLines[key] == nil {
                Color.clear.frame(height: 20)
                    .alignmentGuide(.bottom) { $0[.top] }
                    .onGeometryChange(for: LinePlace.self) { LinePlace(rect: $0.frame(in: .named(Self.pane)), line: nil, isWhole: false) } action: { lineAt = $0 }
                    .allowsHitTesting(false)
            }
        }
        .padding(.bottom, showsCard ? 0 : 2)
        .onChange(of: chat.pageLines[key]?.words) { lineIsWhole = false }
        .onChange(of: chat.holdsPages) { _, holds in
            guard !holds else { return }
            if let wanted = heldHeight {
                height = wanted
                heldHeight = nil
            }
            if heldPartMissing {
                partMissing = true
                heldPartMissing = false
            }
            if heldCard {
                showsCard = true
                heldCard = false
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { isInSight = $0 }
        .onChange(of: scheme) { partMissing = false }
        .task(id: Fetch(isReady: isSettled && isInSight, isCard: showsCard, reading: chat.rereads[path] ?? 0)) {
            await fetch()
        }
    }

    /// Fetched once the reply is finished and the page is in sight, and again only when the
    /// bot may have written it again: as the Mac's.
    private func fetch() async {
        let wanted = chat.rereads[path] ?? 0
        if showsCard {
            if wanted != reading {
                reading = wanted
                chat.pageWasRead(at: key, well: false)
            }
            return
        }
        guard isSettled, isInSight else { return }
        if let shown = page {
            guard wanted != reading else { return }
            do {
                let scope = roster.filesScope
                let file = try await roster.file(at: path, from: target, limit: Self.limit, within: scope, reading: wanted)
                let source = String(data: file.data, encoding: .utf8)
                let files = if let source { try await PageFiles.fetch(for: source, at: path, from: target, roster: roster, within: scope, reading: wanted) } else { PageFiles() }
                guard !Task.isCancelled else { return }
                reading = wanted
                if let source, source != shown.source || files != shown.files {
                    partMissing = false
                    heldPartMissing = false
                    page = (source, files, shown.rules, shown.store)
                }
                chat.pageWasRead(at: key, well: source != nil)
            } catch is CancellationError {
            } catch {
                reading = wanted
                chat.pageWasRead(at: key, well: false)
            }
            return
        }
        do {
            // Without every one of the ways a page is kept in, it is not shown.
            guard PageKeeping.canKeepIn, let store = PageKeeping.closedStore(), let rules = await PageKeeping.rules.value else {
                showsCard = true
                return
            }
            let scope = roster.filesScope
            let file = try await roster.file(at: path, from: target, limit: Self.limit, within: scope, reading: wanted)
            guard !Task.isCancelled else { return }
            guard let source = String(data: file.data, encoding: .utf8) else {
                showsCard = true
                if wanted > 0 { chat.pageWasRead(at: key, well: false) }
                return
            }
            let files = try await PageFiles.fetch(for: source, at: path, from: target, roster: roster, within: scope, reading: wanted)
            guard !Task.isCancelled else { return }
            page = (source, files, rules, store)
            reading = wanted
            if wanted > 0 { chat.pageWasRead(at: key) }
        } catch is CancellationError {
        } catch {
            why = HandedFile.text(for: error)
            isGone = HandedFile.isGone(error)
            showsCard = true
            if wanted > 0 { chat.pageWasRead(at: key, well: false) }
        }
    }

    private struct Fetch: Equatable {
        let isReady: Bool
        let isCard: Bool
        let reading: Int
    }

    /// What the page asks to send, sent in its chat with the keeper's word on whether the
    /// page is still in sight.
    private var sends: PageKeeper.Sends {
        { [chat, target, roster, key, path] words, seen in
            await chat.send(fromPage: words, at: key, showing: path, to: target, through: roster, seen: seen)
        }
    }
}

/// The line under a page that sent its bot something, drawn by the app and never by the
/// page: the words exactly as sent, and how the page is getting on with them.
struct SentLine: View {
    let line: ChatModel.PageLine
    let theme: Theme
    /// Shown whole: there is nothing to hover over on a phone, so a tap shows all of it.
    @Binding var whole: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if whole {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    arrow
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "Sent \u{201C}\(line.words)\u{201D}")
                            .fixedSize(horizontal: false, vertical: true)
                        status
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        arrow
                        // On one line, so nothing can stand below it unseen, until it is tapped.
                        Text(verbatim: "Sent \u{201C}\(Self.oneLine(line.words))\u{201D}")
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    status
                }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(theme.secondaryText)
        .contentShape(Rectangle())
        .onTapGesture { whole.toggle() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sent \(line.words)" + (line.status == .updating ? ", updating" : line.status == .updated ? ", updated" : ""))
    }

    private var arrow: some View {
        Image(systemName: "arrow.turn.down.right")
            .font(.system(size: 11, weight: .medium))
    }

    /// How the page is getting on: beside the words, or under them once they are shown whole.
    @ViewBuilder
    private var status: some View {
        switch line.status {
        case .updating?: SweptText("Updating…", theme: theme, size: 13, isMoving: !reduceMotion).fixedSize()
        case .updated?: Text("Updated").fixedSize()
        case nil: EmptyView()
        }
    }

    /// The words on one line: every run of spaces, tabs and line breaks as one space.
    static func oneLine(_ words: String) -> String {
        words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The frame a bot's page is shown in. What keeps the page inside it is the Mac's
/// (`PageKeeping`, `PageKeeper`); here is only what a phone adds: the screen it is on, the
/// menus a press brings up, scrolling, and the keyboard.
struct PageFrame: UIViewRepresentable {
    let html: String
    var files = PageFiles()
    let rules: WKContentRuleList
    let store: WKWebsiteDataStore
    var isSpace = false
    var capture: SpaceCapture?
    var sends: PageKeeper.Sends?
    var lineInSight = false
    var heldAt: CGFloat?
    let tell: (PageNews) -> Void

    /// The web view for a page. `store` is one made by `PageKeeping.closedStore`, for this
    /// page alone; only where `PageKeeping.canKeepIn` says a page can be kept in.
    @MainActor
    static func makeView(rules: WKContentRuleList, store: WKWebsiteDataStore, keeper: Keeper) -> PageView {
        let view = PageView(frame: .zero, configuration: PageKeeping.configuration(rules: rules, store: store, keeper: keeper))
        view.navigationDelegate = keeper
        view.uiDelegate = keeper
        // No preview of a link held down, no finding in the page, nothing to inspect it with.
        view.allowsLinkPreview = false
        view.isFindInteractionEnabled = false
        view.isInspectable = false
        // Clear, so the page sits on the bubble.
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.bounces = false
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        // Never taking the keyboard because the page asked for it, which would take it from
        // the message box. No public name; without it a page's `focus()` still brings up no
        // keyboard on a phone unless the person touched the page.
        let suppress = NSSelectorFromString("_setShouldSuppressFirstResponderChanges:")
        if view.responds(to: suppress) { view.setValue(true, forKey: "shouldSuppressFirstResponderChanges") }
        return view
    }

    func makeCoordinator() -> Keeper { Keeper(isSpace: isSpace) }

    func makeUIView(context: Context) -> PageView {
        let view = Self.makeView(rules: rules, store: store, keeper: context.coordinator)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: PageView, context: Context) {
        context.coordinator.tell = tell
        context.coordinator.sends = isSpace ? nil : sends
        context.coordinator.lineInSight = lineInSight
        context.coordinator.heldAt = heldAt
        view.accessibilityElementsHidden = capture != nil
        capture?.view = view
        context.coordinator.view = view
        context.coordinator.show(html, besides: files, in: view)
    }

    /// The web view's settings hold on to the keeper, and so to all it tells, until told
    /// to let go.
    static func dismantleUIView(_ view: PageView, coordinator: Keeper) {
        coordinator.stop()
        view.stopLoading()
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    /// The keeper as a phone has it: a link opens in the browser, and the page's line is
    /// seen only while the app is in front, the chat is the screen showing and nothing is
    /// presented over it.
    @MainActor
    final class Keeper: PageKeeper {
        private let isSpace: Bool
        override var supportsChat: Bool { !isSpace }

        init(isSpace: Bool = false) {
            self.isSpace = isSpace
            super.init()
            guard !isSpace else { return }
            opens = { url in
                guard PageKeeper.isOnTheWeb(url) else { return }
                UIApplication.shared.open(url)
            }
        }

        override func windowShows() -> Bool {
            guard let view else { return false }
            return Self.inFront(view)
        }

        override func fitsChanged(_ fits: Bool) {
            (view as? PageView)?.fits = fits
        }

        /// In a window that is key and the one in use, in a scene in front, in an app that is active, with no
        /// sheet, alert, picker or other screen presented over it from anywhere in the
        /// window, and neither it nor anything it is in hidden. A chat covered by a screen
        /// pushed over it has left the window; while one is being pushed or swiped back, or a
        /// sheet is coming or going, it is not taken as showing, nor when it is not the
        /// screen on top of its stack.
        static var inFront: (UIView) -> Bool = { view in
            guard UIApplication.shared.applicationState == .active, let window = view.window, window.isKeyWindow,
                  window.windowScene?.activationState == .foregroundActive,
                  // On an iPad another app's window can be over this one, which stays key in
                  // a scene still active; only this says the window is not the one in use.
                  view.traitCollection.activeAppearance != .inactive,
                  sequence(first: view, next: \.superview).allSatisfy({ !$0.isHidden && $0.alpha > 0 }),
                  let root = window.rootViewController
            else { return false }
            for case let controller as UIViewController in sequence(first: view as UIResponder, next: \.next) {
                if controller.transitionCoordinator != nil { return false }
                if let stack = controller.parent as? UINavigationController, stack.topViewController !== controller { return false }
            }
            return !root.presentsAnything && !Wide.paletteIsOpen
        }
    }
}

extension UIViewController {
    /// A sheet, alert, picker, popover or other screen is presented over this one or over
    /// anything in it.
    var presentsAnything: Bool {
        presentedViewController != nil || children.contains { $0.presentsAnything }
    }
}

/// The web view a page is shown in.
final class PageView: WKWebView {
    /// All of the page's height is showing, so up and down are the chat's; a page wider
    /// than its frame still scrolls sideways.
    var fits = true {
        didSet { scrolls() }
    }
    private var widths: NSKeyValueObservation?

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        widths = scrollView.observe(\.contentSize) { [weak self] _, _ in
            DispatchQueue.main.async { self?.scrolls() }
        }
    }

    required init?(coder: NSCoder) { nil }

    /// Made narrower, as a phone turned or folded, a page may now be wider than its frame.
    override func layoutSubviews() {
        super.layoutSubviews()
        scrolls()
        refusesDrops()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refusesDrops()
    }

    /// Nothing dropped reaches the page: a file dropped on a file field would be handed to it
    /// without a picker. WebKit gives its view its drop handling when it comes into a window.
    private func refusesDrops() {
        func strip(_ view: UIView) {
            for interaction in view.interactions where interaction is UIDropInteraction { view.removeInteraction(interaction) }
            view.subviews.forEach(strip)
        }
        strip(self)
    }

    private func scrolls() {
        scrollView.isScrollEnabled = !fits || scrollView.contentSize.width > scrollView.bounds.width + 1
        scrollView.alwaysBounceVertical = false
    }

    /// Only Copy, as the Mac's menu: the rest of a web view's menu looks the words up,
    /// shares them, translates them or searches the web for them, all outside.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(copy(_:))
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        for menu: UIMenu.Identifier in [.lookup, .share, .learn, .speech, .replace, .format, .find, .autoFill, .transformations, .textStyle, .writingDirection] {
            builder.remove(menu: menu)
        }
    }
}
