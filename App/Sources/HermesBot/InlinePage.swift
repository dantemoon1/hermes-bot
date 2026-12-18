import AppKit
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import WebKit

/// A page a bot wrote and placed in its reply with `::preview{file="page.html"}`: a chart,
/// or some small thing to click, shown where it stands and as tall as what is in it.
///
/// What a bot writes is not to be trusted, so the page is kept to itself (`PageFrame`). A
/// page that cannot be shown so is a file like any other.
struct InlinePage: View {
    let path: String
    let target: ChatTarget
    let roster: RosterModel
    /// The chat it stands in, which sends what the page asks to send, and its place there
    /// (`ChatModel.pageKey`). Without a chat the page can send nothing.
    var chat: ChatModel?
    var key = ""
    /// The reply it stands in is finished. Until then the file may be half written, and
    /// is not fetched.
    var isSettled = true

    init(path: String, target: ChatTarget, roster: RosterModel, chat: ChatModel? = nil, key: String = "", isSettled: Bool = true) {
        self.path = path
        self.target = target
        self.roster = roster
        self.chat = chat
        self.key = key
        self.isSettled = isSettled
    }

    init(path: String, bot: Bot, roster: RosterModel, chat: ChatModel? = nil, key: String = "", isSettled: Bool = true) {
        self.init(path: path, target: ChatTarget(bot), roster: roster, chat: chat, key: key, isSettled: isSettled)
    }
    /// On screen, or near it. A page far up a long chat is not fetched until it is.
    @State private var isInSight = false
    @State private var previewRevision = 0
    @State private var page: (source: String, files: PageFiles, rules: WKContentRuleList, store: WKWebsiteDataStore)?
    /// It could not be shown as a page, and is a file like any other from then on,
    /// with why said on it.
    @State private var showsCard = false
    @State private var why = "This page can't be shown here."
    /// The gateway said the page's file is not there.
    @State private var isGone = false
    /// As the page says it is, once it has said.
    @State private var height: CGFloat?
    @State private var partMissing = false
    /// Which reading of the file the page shows (`ChatModel.rereads`).
    @State private var reading = 0
    /// The height the page asked for while heights were held, given it once they are not,
    /// and likewise the notice that part of it could not be had.
    @State private var heldHeight: CGFloat?
    @State private var heldPartMissing = false
    /// The page ended while heights were held: it becomes a card once they are not.
    @State private var heldCard = false
    /// Where the line under the page is, or will be, in the chat (`ChatView.pane`).
    @State private var lineAt: CGRect?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.chatClear) private var chatClear
    @Environment(\.isCovered) private var isCovered
    @Environment(\.spacesPresented) private var spacesPresented

    /// The page has been laid out, and where its line is, or will be, is in the part of the
    /// chat nothing floats over, with no panel over the window. Only then may the page send,
    /// so that what it sends is seen as it goes. Whether the window itself is in sight is
    /// for the keeper to ask, at the moment of sending (`Keeper.canShowLine`).
    private var lineInSight: Bool {
        guard height != nil || showsCard, !isCovered, let chatClear, let lineAt, lineAt.height > 0 else { return false }
        return lineAt.minY >= chatClear.lowerBound && lineAt.maxY <= chatClear.upperBound
    }

    /// The most a page may weigh to be shown. Anything larger is a file.
    static let limit = 2_000_000

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 6) {
            if showsCard {
                HandedFile(path: path, target: target, roster: roster, isSettled: isSettled, why: why, isGone: isGone)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack {
                        if height == nil {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(theme.codeBlock)
                                .overlay(ProgressView().controlSize(.small))
                                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
                                .accessibilityLabel("Loading page, \(ReplyFormat.name(of: path))")
                        }
                        // A covered WebKit layer can stay blank after the Space closes.
                        // Keep the measured slot and source but release its renderer.
                        if let page, !spacesPresented || target.bot == nil {
                            PageFrame(html: PageFrame.document(page.source, scheme: scheme), files: page.files, rules: page.rules, store: page.store, sends: sends, lineInSight: lineInSight, heldAt: chat?.holdsPages == true ? (height ?? 120) : nil) { news in
                                switch news {
                                // Held while a page's message is on its way, so no page can move
                                // the line out of sight once it has been seen to be in sight.
                                case .height(let said): if chat?.holdsPages == true { heldHeight = said } else { height = said }
                                // Nor can the notice above the line push the line down meanwhile.
                                case .partMissing: if chat?.holdsPages == true { heldPartMissing = true } else { partMissing = true }
                                case .ended: if chat?.holdsPages == true { heldCard = true } else { showsCard = true }
                                }
                            }
                            // Renew the renderer from its in-memory source after a native
                            // bookmark action. WebKit can otherwise leave a blank layer.
                            .id(previewRevision)
                            // Not seen until it has said how tall it is.
                            .opacity(height == nil ? 0 : 1)
                        }
                    }
                    .frame(maxWidth: PageFrame.widest)
                    .frame(height: height ?? 120)
                    if partMissing {
                        Text("Part of this page couldn't be loaded here.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .padding(.top, 2)
            }
            if isSettled, let bot = target.bot, let chat, !isGone {
                KeepInSpaces(roster: roster, bot: bot, chat: chat, path: path) { previewRevision += 1 }
            }
            // Under the page, or under the card it became: what was sent stays in sight.
            if let line = chat?.pageLines[key] {
                SentLine(line: line, theme: theme)
            }
        }
        // Where the line is, or, before there is one, the room just below where it will go.
        .overlay(alignment: .bottom) {
            let hasLine = chat?.pageLines[key] != nil
            Color.clear.frame(height: 20)
                .alignmentGuide(.bottom) { hasLine ? $0[.bottom] : $0[.top] }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ChatView.pane)) } action: { lineAt = $0 }
                .allowsHitTesting(false)
        }
        .padding(.bottom, showsCard ? 0 : 2)
        .onChange(of: chat?.holdsPages == true) { _, holds in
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
        // Loaded again in the other colours, where it may ask for other things.
        .onChange(of: scheme) { partMissing = false }
        // Fetched once the reply is finished and the page is in sight, and again only when
        // the bot may have written it again.
        .task(id: Fetch(isReady: isSettled && isInSight, isCard: showsCard, reading: chat?.rereads[path] ?? 0)) {
            let wanted = chat?.rereads[path] ?? 0
            // A card has no page to read again: its line says no more than that it was sent.
            if showsCard {
                if wanted != reading {
                    reading = wanted
                    chat?.pageWasRead(at: key, well: false)
                }
                return
            }
            guard isSettled, isInSight else { return }
            if let shown = page {
                guard wanted != reading else { return }
                do {
                    // The page and the files beside it, all past what was kept and from the one
                    // gateway: the bot may have written any of them again.
                    let scope = roster.filesScope
                    let file = try await roster.file(at: path, from: target, limit: Self.limit, within: scope, reading: wanted)
                    let source = String(data: file.data, encoding: .utf8)
                    let files = if let source { try await PageFiles.fetch(for: source, at: path, from: target, roster: roster, within: scope, reading: wanted) } else { PageFiles() }
                    // Nothing is taken as read until all of it has come: one left half way, by
                    // scrolling away, is read again when it is next in sight.
                    guard !Task.isCancelled else { return }
                    reading = wanted
                    // Shown again only if it changed. One that can no longer be read stays as it was.
                    if let source, source != shown.source || files != shown.files {
                        // What the page as it was could not have is not this one's to say.
                        partMissing = false
                        heldPartMissing = false
                        page = (source, files, shown.rules, shown.store)
                    }
                    chat?.pageWasRead(at: key, well: source != nil)
                } catch is CancellationError {
                } catch {
                    reading = wanted
                    chat?.pageWasRead(at: key, well: false)
                }
                return
            }
            do {
                // Without every one of the ways a page is kept in, it is not shown.
                guard PageFrame.canKeepIn, let store = PageFrame.closedStore(), let rules = await PageFrame.rules.value else {
                    showsCard = true
                    return
                }
                // The page and the files beside it, all from the one gateway; past what was kept
                // when the bot may have written it again since.
                let scope = roster.filesScope
                let file = try await roster.file(at: path, from: target, limit: Self.limit, within: scope, reading: wanted)
                guard !Task.isCancelled else { return }
                guard let source = String(data: file.data, encoding: .utf8) else {
                    showsCard = true
                    if wanted > 0 { chat?.pageWasRead(at: key, well: false) }
                    return
                }
                // Scripts and stylesheets it names beside it, put in its place.
                // Past what was kept too, for a page shown afresh after the bot may have
                // written the files beside it again (Codex, PR 36).
                let files = try await PageFiles.fetch(for: source, at: path, from: target, roster: roster, within: scope, reading: wanted)
                guard !Task.isCancelled else { return }
                page = (source, files, rules, store)
                reading = wanted
                if wanted > 0 { chat?.pageWasRead(at: key) }
            } catch is CancellationError {
            } catch {
                why = HandedFile.text(for: error)
                // Only the page's own file: a file beside it that is missing is passed over
                // (`PageFiles.fetch`), so a 404 here is the page itself.
                isGone = HandedFile.isGone(error)
                showsCard = true
                if wanted > 0 { chat?.pageWasRead(at: key, well: false) }
            }
        }
    }

    private struct Fetch: Equatable {
        let isReady: Bool
        let isCard: Bool
        let reading: Int
    }

    /// What the page asks to send, sent in its chat with the keeper's word on whether the
    /// page is still in sight.
    private var sends: PageFrame.Sends? {
        guard let chat else { return nil }
        return { [target, roster, key, path] words, seen in
            await chat.send(fromPage: words, at: key, showing: path, to: target, through: roster, seen: seen)
        }
    }
}

/// The line under a page that sent its bot something, drawn by the app and never by the
/// page: the words exactly as sent, and how the page is getting on with them.
struct SentLine: View {
    let line: ChatModel.PageLine
    let theme: Theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 9.5, weight: .medium))
                // On one line, so nothing can stand below it unseen; all of it on hover.
                Text(verbatim: "Sent \u{201C}\(Self.oneLine(line.words))\u{201D}")
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(line.words)
            Spacer(minLength: 0)
            // Never cut or wrapped: the words give way to it.
            Group {
                switch line.status {
                case .updating?: SweptText("Updating…", theme: theme, size: 11.5, isMoving: !reduceMotion)
                case .updated?: Text("Updated").lineLimit(1)
                case nil: EmptyView()
                }
            }
            .fixedSize()
        }
        .font(.system(size: 11.5))
        .foregroundStyle(theme.secondaryText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sent \(line.words)" + (line.status == .updating ? ", updating" : line.status == .updated ? ", updated" : ""))
    }

    /// The words on one line: every run of spaces, tabs and line breaks as one space, so
    /// none can push the rest out of sight.
    static func oneLine(_ words: String) -> String {
        words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The frame a bot's page is shown in. What keeps the page inside it is the same on the
/// Mac and the iPhone, and is described with it (`PageKeeping`, `PageKeeper`); here is
/// only what a Mac adds: the window it is in, the menu, the wheel, and the keyboard.
struct PageFrame: NSViewRepresentable {
    let html: String
    var files = PageFiles()
    let rules: WKContentRuleList
    let store: WKWebsiteDataStore
    /// Sends the bot what the page asked to send, and says whether it went. Nil where the
    /// page has no chat to send in.
    var sends: Sends?
    /// Where the line under the page goes is in the clear part of the chat.
    var lineInSight = false
    /// The height the frame is held at while heights are held, which may be less than the
    /// page asked for: then it scrolls itself.
    var heldAt: CGFloat?
    /// A Space can report layout, but can neither send nor open links.
    var space: SpaceCapture?
    let tell: (News) -> Void

    typealias Sends = PageKeeper.Sends
    typealias News = PageNews

    static var widest: CGFloat { PageKeeping.widest }
    static var tallest: CGFloat { PageKeeping.tallest }
    static var rules: Task<WKContentRuleList?, Never> { PageKeeping.rules }
    static var canKeepIn: Bool { PageKeeping.canKeepIn }

    static func document(_ source: String, scheme: ColorScheme) -> String {
        PageKeeping.document(source, scheme: scheme)
    }

    @MainActor
    static func closedStore() -> WKWebsiteDataStore? { PageKeeping.closedStore() }

    /// The web view for a page. `store` is one made by `closedStore`, for this page
    /// alone; only where `canKeepIn` says a page can be kept in.
    @MainActor
    static func makeView(rules: WKContentRuleList, store: WKWebsiteDataStore, keeper: Keeper) -> PageView {
        let view = PageView(frame: .zero, configuration: PageKeeping.configuration(rules: rules, store: store, keeper: keeper))
        view.navigationDelegate = keeper
        view.uiDelegate = keeper
        view.allowsLinkPreview = false
        // Clear, so the page sits on the bubble; and never taking the keyboard because the
        // page asked for it, which would take it from the message box. (A click in the
        // page still gives it the keyboard.) Neither has a public name, and without
        // either the page is still kept in.
        for (setting, value) in [("drawsBackground", false), ("shouldSuppressFirstResponderChanges", true)] {
            let setter = "_set" + setting.prefix(1).uppercased() + setting.dropFirst() + ":"
            if view.responds(to: NSSelectorFromString(setter)) { view.setValue(value, forKey: setting) }
        }
        return view
    }

    func makeCoordinator() -> Keeper { Keeper(isSpace: space != nil) }

    func makeNSView(context: Context) -> PageView {
        let view = Self.makeView(rules: rules, store: store, keeper: context.coordinator)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: PageView, context: Context) {
        context.coordinator.tell = tell
        space?.view = view
        context.coordinator.sends = context.coordinator.supportsChat ? sends : nil
        context.coordinator.lineInSight = lineInSight
        context.coordinator.heldAt = heldAt
        context.coordinator.view = view
        context.coordinator.show(html, besides: files, in: view)
    }

    /// The web view's settings hold on to the keeper, and so to all it tells, until told
    /// to let go.
    static func dismantleNSView(_ view: PageView, coordinator: Keeper) {
        coordinator.stop()
        view.stopLoading()
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    /// The keeper as a Mac has it: a link opens in the browser, and the page's line is seen
    /// only in a window showing, in front, in an app in front.
    @MainActor
    final class Keeper: PageKeeper {
        private let isSpace: Bool
        override var supportsChat: Bool { !isSpace }

        init(isSpace: Bool = false) {
            self.isSpace = isSpace
            super.init()
            if !isSpace { opens = { NSWorkspace.shared.open($0) } }
        }

        override func windowShows() -> Bool {
            guard let window = view?.window else { return false }
            return Self.inFront(window)
        }

        override func fitsChanged(_ fits: Bool) {
            (view as? PageView)?.fits = fits
        }

        /// A window showing, not behind another or in the Dock, in the app in front. Tests,
        /// whose app is never in front, ask less.
        static var inFront: (NSWindow) -> Bool = { window in
            NSApp.isActive && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
                // Nor with a sheet, an alert or a file picker over it, as the message box asks too.
                && window.isKeyWindow && window.attachedSheet == nil && NSApp.modalWindow == nil
        }
    }
}

/// The web view a page is shown in.
final class PageView: WKWebView {
    /// All of the page is showing, so there is nothing in it to scroll up or down.
    var fits = true

    /// Scrolling up and down is the chat's, unless the page is taller than its frame.
    override func scrollWheel(with event: NSEvent) {
        if fits, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    /// Nothing dropped reaches the page: a file dropped on a file field would be handed to it
    /// without a picker.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    /// Only Copy: the rest of a web view's menu reloads, opens windows or downloads.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        for item in menu.items where item.identifier?.rawValue != "WKMenuItemIdentifierCopy" { menu.removeItem(item) }
    }
}
