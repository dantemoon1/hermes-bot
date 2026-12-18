import Foundation
import HermesBotUI
import SwiftUI
import WebKit
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// What keeps a page a bot wrote inside its frame, the same on the Mac and on the iPhone:
/// the head it is given, the rule that turns every request away, the settings with no
/// public name, the store it keeps nothing in, and our own scripts. Each app makes its own
/// web view from these (`PageFrame`), and its own `PageKeeper` decides what the page may do.
///
/// A page may run its own scripts, since a chart is drawn by one. It may do nothing else
/// (owner's choice, 2026-11-24):
/// - It reaches no network at all, the gateway and this device's own network included. Its
///   own first line is a policy that allows nothing from anywhere (`policy`), a rule
///   given to the web view turns every request away whatever the page says (`rules`),
///   and the ways round both are turned off: calls between browsers, the camera and
///   microphone, and connections opened ahead of a link being followed (`closedStore`).
/// - It is handed to the web view as words, never as an address: it comes from nowhere,
///   so it shares nothing with the gateway, with files on this device or with another page,
///   and what it stores is gone when it is.
/// - It can go nowhere. The frame loads the page once and refuses everything after.
///   A link to the web opens in the person's browser when the person clicks it or
///   presses Return on it, once for each time, and never because a script did.
/// - It is told nothing but the app's colours and font, and given nothing but the files
///   it names beside it (`PageFiles`), which the app fetched for it. It says nothing back
///   but how tall it is and what it sends its bot.
/// - It can send its bot a message as in Hermes's own app (owner's choice, 2026-11-25):
///   by a real click on something marked `data-hermes-send`, or by `window.hermes.send`
///   from its scripts. Every one is shown on the line under it, which the app draws, and
///   goes only while that line is in sight (`PageKeeper.canShowLine`), asked when the page
///   sends and again just before the message goes; one a second at most in the whole app.
///   It is told only whether it went (`PageKeeper.admit`).
public enum PageKeeping {
    /// As Hermes tells a bot: the frame is as wide as the chat up to 960, and as tall as
    /// what is in it up to 1200, past which the page scrolls.
    public static let widest: CGFloat = 960
    public static let tallest: CGFloat = 1200

    /// Allows a page what is written in it and nothing from anywhere else.
    public static let policy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:; base-uri 'none'; form-action 'none'"

    /// The rule given to the web view: every request is turned away.
    public static let ruleList = #"[{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}}]"#

    /// Turns away every request a page makes, whatever its own policy has come to.
    public static let rules: Task<WKContentRuleList?, Never> = Task { @MainActor in
        try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "hermes-bot-page", encodedContentRuleList: ruleList)
    }

    /// Settings the web view has no public name for, by the names it answers to.
    static let turnedOff = [("peerConnectionEnabled", "_setPeerConnectionEnabled:"), ("mediaDevicesEnabled", "_setMediaDevicesEnabled:")]

    /// Whether calls between browsers can be turned off, which neither the policy nor the
    /// rule covers. Where they cannot, no page is shown; nor where `closedStore` makes
    /// nothing.
    @MainActor
    public static let canKeepIn: Bool = {
        let preferences = WKPreferences()
        return turnedOff.allSatisfy { preferences.responds(to: NSSelectorFromString($0.1)) }
    }()

    /// The page as it is given to the web view: a head of our own, with the policy and
    /// then the app's look, and after it the page exactly as written. Nothing of the
    /// page's is read to decide where ours goes, so nothing in it can come before the
    /// policy; its own styles, coming after the look, can change it. Every page is
    /// laid out as a page of today, whether or not it says it is one.
    public enum SpaceView: String { case card, detail }

    public static func document(_ source: String, scheme: ColorScheme, fontSize: Int = 14,
                                space: SpaceView? = nil, cardHeight: Int = 280) -> String {
        let theme = Theme(scheme)
        // No colour but the page's own: what stands out is in the colour of the words.
        let look = [
            "color-scheme": scheme == .dark ? "dark" : "light",
            "--foreground": css(theme.text), "--muted-foreground": css(theme.secondaryText), "--accent": css(theme.text),
            "--border": css(theme.hairline), "--card": css(theme.codeBlock),
        ].sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ";")
        #if os(iOS)
        // A phone lays a page with no word on its width out as wide as a desktop's and
        // shrinks it; this one is as wide as its frame.
        let width = "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
        // Holding a page is holding its bubble, whose words are not chosen a piece at a
        // time on a phone; what is typed into is.
        let touch = "html{-webkit-user-select:none;-webkit-touch-callout:none}input,textarea,select,[contenteditable]{-webkit-user-select:auto}"
        #else
        let width = ""
        let touch = ""
        #endif
        // Expose only the layout in CSS pixels. Keep the policy ahead of all page content.
        let root = space.map { "<html data-space-view=\"\($0.rawValue)\">" } ?? ""
        let layout = space == nil ? "" : ";--space-width:100vw;--space-max-height:\(cardHeight)px"
        return "<!doctype html>" + root + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">" + width
            + "<style>:root{\(look)\(layout)}html,body{margin:0;padding:0;background:transparent;color:var(--foreground);font:\(fontSize)px -apple-system,system-ui,sans-serif}\(touch)</style>"
            + source
    }

    static func css(_ color: Color) -> String {
        #if canImport(AppKit)
        let color = NSColor(color).usingColorSpace(.sRGB) ?? .gray
        let parts = [color.redComponent, color.greenComponent, color.blueComponent].map { String(Int(($0 * 255).rounded())) }
        return "rgba(\(parts.joined(separator: ",")),\((color.alphaComponent * 1000).rounded() / 1000))"
        #else
        var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0.5, 0.5, 0.5, 1)
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let parts = [red, green, blue].map { String(Int((min(max($0, 0), 1) * 255).rounded())) }
        return "rgba(\(parts.joined(separator: ",")),\((alpha * 1000).rounded() / 1000))"
        #endif
    }

    /// Run apart from the page's own scripts, which can neither see it nor speak as it.
    @MainActor public static let world = WKContentWorld.world(name: "hermes-bot")

    /// Our own script, run in every page before anything of the page's, given the files
    /// the page names beside it. Handed over as a JSON value inside a script, never as
    /// part of the page, so nothing in a file can end the element it is placed in.
    public static func watching(besides files: PageFiles) -> String {
        let given: [String: Any] = ["script": files.scripts, "style": files.styles, "types": PageFiles.scriptTypes.sorted()]
        let json = (try? JSONSerialization.data(withJSONObject: given, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{\"script\": {}, \"style\": {}, \"types\": []}"
        return "(function (files) {\n" + watchingBody + "\n})(" + json + ");"
    }

    static let watchingBody = """
        var say = function (what) { window.webkit.messageHandlers.page.postMessage(what); };
        // Taken before the page has anything in it. An element of the page's can stand in
        // for a document's or a window's own by its name (`<img name="createElement">`),
        // never for these.
        var listen = EventTarget.prototype.addEventListener;
        var make = Document.prototype.createElement;
        var bodyOf = Object.getOwnPropertyDescriptor(Document.prototype, "body").get;
        var rootOf = Object.getOwnPropertyDescriptor(Document.prototype, "documentElement").get;
        var stateOf = Object.getOwnPropertyDescriptor(Document.prototype, "readyState").get;
        var told = false;
        var missing = function () { if (!told) { told = true; say({ missed: true }); } };
        // Only what the web view itself made known, heard before the page's own scripts
        // can hear it, and never an event a script made up: a request it refused, and a
        // part of the page it could not load.
        listen.call(window, "securitypolicyviolation", function (event) { if (event.isTrusted) missing(); }, true);
        listen.call(window, "error", function (event) { if (event.isTrusted && event.target instanceof Element) missing(); }, true);
        // A video taken out to the whole screen, as a phone's own player takes one, which
        // nothing turns off: brought back to its frame at once, until it says it is back.
        // Heard here only from the page's own document; the window it goes to taking the
        // keyboard is heard too (`PageKeeper`), from a frame or a shadow tree.
        var whole = function (event) { if (event.isTrusted) say({ wholeScreen: event.target.webkitPresentationMode !== "inline" }); };
        listen.call(window, "webkitbeginfullscreen", whole, true);
        listen.call(window, "webkitendfullscreen", whole, true);
        listen.call(window, "webkitpresentationmodechanged", whole, true);
        // The files the page names beside it, put in place of the names as the web view
        // reads the page, before a script is run or a stylesheet looked for. What the web
        // view takes for a script or a stylesheet is one; nothing else is.
        var own = Object.prototype.hasOwnProperty;
        var follows = Node.prototype.compareDocumentPosition;
        var tell = EventTarget.prototype.dispatchEvent;
        var trim = function (text) { return String(text || "").replace(/^[\\t\\n\\f\\r ]+|[\\t\\n\\f\\r ]+$/g, ""); };
        var key = function (name) { return trim(name).replace(/^(?:\\.\\/)+/, ""); };
        var tokens = function (text) { return " " + String(text || "").toLowerCase().replace(/[\\t\\n\\f\\r ]+/g, " ") + " "; };
        var typeOf = function (script) { return trim(script.getAttribute("type")).toLowerCase(); };
        var runs = function (script) { return files.types.indexOf(typeOf(script)) >= 0 && (typeOf(script) === "module" || !script.hasAttribute("nomodule")); };
        // Scripts run as the page is read, given their file, still to be told they have
        // loaded: told once the web view has read past them, so after they have run.
        // A deferred script or a module is not told.
        var running = [];
        var loaded = function (script) { try { tell.call(script, new Event("load")); } catch (error) {} };
        var placed = new WeakMap();
        var take = function (node) {
            if (node instanceof HTMLScriptElement) {
                // Only one the web view is reading from the page. One a script of the page's
                // made (which the web view marks as running whenever it is ready, though no
                // attribute says so) has been tried already, and failed.
                if (stateOf.call(document) !== "loading" || node.async && !node.hasAttribute("async")) return;
                if (!node.hasAttribute("src") || !runs(node)) return;
                var name = key(node.getAttribute("src"));
                if (!own.call(files.script, name)) return missing();
                var text = files.script[name];
                var module = typeOf(node) === "module";
                node.removeAttribute("src");
                if (!module && node.hasAttribute("defer") && !node.hasAttribute("async")) {
                    // To run when the page has been read, in its turn among the others: a
                    // module, which the web view runs then, that runs the file as the
                    // script it is.
                    text = '{ const script = Document.prototype.createElement.call(document, "script"); script.text = ' + JSON.stringify(text)
                        + '; Node.prototype.appendChild.call(Object.getOwnPropertyDescriptor(Document.prototype, "documentElement").get.call(document), script); }';
                    node.setAttribute("type", "module");
                    module = true;
                }
                node.text = text;
                placed.set(node, text);
                if (!module) running.push(node);
            } else if (node instanceof HTMLLinkElement) {
                var rel = tokens(node.getAttribute("rel"));
                if (!node.hasAttribute("href") || rel.indexOf(" stylesheet ") < 0 || rel.indexOf(" alternate ") >= 0) return;
                var sheet = key(node.getAttribute("href"));
                if (!own.call(files.style, sheet)) return missing();
                var style = make.call(document, "style");
                Array.prototype.forEach.call(node.attributes, function (attribute) {
                    if (!/^(rel|href|disabled)$/i.test(attribute.name)) style.setAttribute(attribute.name, attribute.value);
                });
                style.textContent = files.style[sheet];
                node.replaceWith(style);
                if (node.hasAttribute("disabled") && style.sheet) style.sheet.disabled = true;
            }
        };
        // The web view hands over what it reads one element at a time, each as it comes.
        new MutationObserver(function (records) {
            records.forEach(function (record) {
                // Words the page wrote inside the element itself, added after ours.
                var mine = placed.get(record.target);
                if (mine !== undefined && record.target.text !== mine) record.target.text = mine;
                record.addedNodes.forEach(function (node) {
                    running = running.filter(function (script) {
                        // Read past: something after it, in the page (not the words that
                        // were inside it, which ours took the place of).
                        var where = follows.call(script, node);
                        if (script === node || where & 1 || !(where & 4) || where & 16) return true;
                        loaded(script);
                        return false;
                    });
                    try { take(node); } catch (error) {}
                });
            });
        }).observe(document, { childList: true, subtree: true });
        listen.call(window, "DOMContentLoaded", function (event) {
            if (event.isTrusted) running.splice(0).forEach(loaded);
        }, true);
        // A phone sends a tap as a click only to what listens for one itself, so
        // everything marked to send is given an ear that does nothing.
        var has = Element.prototype.hasAttribute, within = Element.prototype.querySelectorAll;
        var ear = function () {};
        var tappable = function (node) {
            if (node instanceof Element && has.call(node, "data-hermes-send")) listen.call(node, "click", ear);
        };
        new MutationObserver(function (changes) {
            changes.forEach(function (change) {
                if (change.type === "attributes") return tappable(change.target);
                change.addedNodes.forEach(function (node) {
                    if (!(node instanceof Element)) return;
                    tappable(node);
                    var inner = within.call(node, "[data-hermes-send]");
                    for (var i = 0; i < inner.length; i++) listen.call(inner[i], "click", ear);
                });
            });
        }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ["data-hermes-send"] });
        // A link the person followed: a click the web view itself says is real, whose
        // nearest thing that a click does something to is the link (not a box to tick
        // that happens to stand inside one), and which the page did not call off.
        listen.call(window, "click", function (event) {
            if (!event.isTrusted || !event.target || !event.target.closest) return;
            // Something marked to send its bot the words it holds, clicked, unless the
            // page called the click off.
            var sender = event.target.closest("[data-hermes-send]");
            var words = sender ? sender.getAttribute("data-hermes-send") : null;
            // A link the person followed: a click the web view itself says is real, whose
            // nearest thing that a click does something to is the link (not a box to tick
            // that happens to stand inside one), and which the page did not call off.
            var acted = event.target.closest("a, area, button, input, select, textarea, label, summary, [contenteditable]:not([contenteditable='false'])");
            var to = null;
            if (acted && /^(a|area)$/i.test(acted.localName) && (acted.hasAttribute("href") || acted.hasAttribute("xlink:href"))) {
                to = typeof acted.href === "string" ? acted.href : acted.href && acted.href.baseVal;
            }
            if (typeof words !== "string" && typeof to !== "string") return;
            setTimeout(function () {
                if (event.defaultPrevented) return;
                if (typeof words === "string") say({ send: words });
                if (typeof to === "string") say({ open: to.trim() });
            }, 0);
        }, true);
        var last = -1;
        var measure = function () {
            var body = bodyOf.call(document), root = rootOf.call(document);
            var height = Math.ceil(body ? Math.max(body.scrollHeight, body.offsetHeight) : root.scrollHeight);
            if (height !== last) { last = height; say({ height: height, frame: innerHeight }); }
        };
        listen.call(document, "DOMContentLoaded", function () {
            var watcher = new ResizeObserver(measure);
            watcher.observe(rootOf.call(document));
            if (bodyOf.call(document)) watcher.observe(bodyOf.call(document));
            measure();
        });
        listen.call(window, "load", measure);
    """

    /// Run as one of the page's own scripts: `window.hermes.send(words)`, as Hermes's own
    /// app gives a page, answered with whether it went. What it asks is decided by
    /// `PageKeeper`, so a page's script calling the handler itself gains nothing.
    static let speaking = """
    (function () {
        var handlers = window.webkit && window.webkit.messageHandlers;
        var handler = handlers && handlers.hermesSend;
        if (!handler) return;
        var send = function (words) {
            if (typeof words !== "string") return Promise.resolve({ ok: false, error: "invalid" });
            // As Hermes's own app does: no answer in five seconds is undelivered, whatever then becomes of it.
            var late = new Promise(function (done) { setTimeout(function () { done({ ok: false, error: "undelivered" }); }, 5000); });
            return Promise.race([handler.postMessage(words).catch(function () { return { ok: false, error: "undelivered" }; }), late]);
        };
        Object.defineProperty(window, "hermes", { value: Object.freeze({ send: send, maxLength: \(PageKeeper.longest) }) });
    })();
    """

    /// A place for what a page stores that is kept in memory only, and that never opens
    /// a connection to a server ahead of being asked to fetch from it. The web view does
    /// that for a link as it is followed, before it asks whether the link may be, so a
    /// page's script following a link of its own could reach any address with it, past
    /// the policy and the rule both. Turning it off has no public name; where a WebKit
    /// no longer answers to these, there is no such place and no page is shown.
    @MainActor
    public static func closedStore() -> WKWebsiteDataStore? {
        let make = NSSelectorFromString("initNonPersistentConfiguration"), use = NSSelectorFromString("_initWithConfiguration:")
        guard let kind = NSClassFromString("_WKWebsiteDataStoreConfiguration") as? NSObject.Type,
              kind.instancesRespond(to: make), kind.instancesRespond(to: NSSelectorFromString("setAllowsServerPreconnect:")),
              WKWebsiteDataStore.instancesRespond(to: use),
              let settings = (kind.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject)?.perform(make)?.takeRetainedValue() as? NSObject
        else { return nil }
        settings.setValue(false, forKey: "allowsServerPreconnect")
        let store = (WKWebsiteDataStore.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject)?.perform(use, with: settings)?.takeRetainedValue() as? WKWebsiteDataStore
        return store?.isPersistent == false ? store : nil
    }

    /// The settings for a page's web view. `store` is one made by `closedStore`, for this
    /// page alone; only where `canKeepIn` says a page can be kept in.
    @MainActor
    public static func configuration(rules: WKContentRuleList, store: WKWebsiteDataStore, keeper: PageKeeper) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.userContentController.add(rules)
        configuration.userContentController.add(keeper, contentWorld: world, name: "page")
        if keeper.supportsChat {
            configuration.userContentController.addScriptMessageHandler(keeper, contentWorld: .page, name: "hermesSend")
        }
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        #if os(iOS)
        configuration.allowsPictureInPictureMediaPlayback = false
        // A video plays in the page's frame, not in the phone's own player over the app.
        configuration.allowsInlineMediaPlayback = true
        // Nothing rewrites a page's words, or sends them away to be.
        configuration.writingToolsBehavior = .none
        configuration.dataDetectorTypes = []
        // As on the phone: an iPad's own way shrinks a page wider than its frame to fit.
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        #endif
        for (setting, _) in turnedOff { configuration.preferences.setValue(false, forKey: setting) }
        return configuration
    }
}

/// What a page says of itself.
public enum PageNews: Equatable, Sendable {
    case height(CGFloat)
    /// Something it asked for could not be had: a file beside it, or anything from the
    /// network. Only as the web view itself makes it known, or as our own script
    /// finds it.
    case partMissing
    /// The page's process ended: it crashed, or used more than it may.
    case ended
}

/// Decides what the page may do, which is to be loaded once, to say how tall it is, and
/// to send its bot a message now and then. Each app says whether its window is in sight
/// (`windowShows`), how a link is opened (`opens`) and what to do when the page comes to fit
/// its frame or not (`fitsChanged`).
@MainActor
open class PageKeeper: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    /// Sends words, asking the second, just before they go, whether the page is still in
    /// sight with its line.
    public typealias Sends = (String, @escaping @MainActor () -> Bool) async -> Bool

    public var tell: (PageNews) -> Void = { _ in }
    public var opens: (URL) -> Void = { _ in }
    /// Space documents have only the isolated layout observer.
    open var supportsChat: Bool { true }
    public var sends: Sends?
    /// Where the line under the page goes is in the clear part of the chat, as last laid out.
    public var lineInSight = false
    public weak var view: WKWebView? { didSet { refit() } }
    public var heldAt: CGFloat? { didSet { if heldAt != oldValue { refit() } } }
    #if os(iOS)
    /// Bringing a video back from the whole screen.
    private var bringingBack: Task<Void, Never>?
    /// Let go of in `stop()`, or when the keeper goes without one.
    nonisolated(unsafe) private var keyWatch: NSObjectProtocol?

    deinit {
        if let keyWatch { NotificationCenter.default.removeObserver(keyWatch) }
    }

    /// Asked again until it is done: asked while the video is still on its way out, it is
    /// not heard.
    private func bringBack(_ webView: WKWebView) {
        bringingBack?.cancel()
        bringingBack = Task { [weak webView] in
            for _ in 0..<20 where !Task.isCancelled {
                await webView?.closeAllMediaPresentations()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
    #endif
    /// How tall the page last said it is, and the height its frame was then to have.
    private var asked: (height: Double, frame: CGFloat)?
    /// Stands in for the whole of `canShowLine` in tests, whose windows are never in front.
    public var seen: (() -> Bool)?
    /// Goes up with each page shown: a message the page as it was asked to send does
    /// not go from the page as it now is.
    private var shownCount = 0
    private var stopped = false
    /// The most a page may send at once (`PageWords.longest`).
    public nonisolated static let longest = PageWords.longest
    /// How long after one page sends anything any page must wait to send again.
    public static let gap = Duration.seconds(1)
    /// When a page last sent, in the whole app: not each page's own, or two pages, or one
    /// page shown afresh, would send twice as often.
    public static var lastSent: ContinuousClock.Instant?
    /// How long a page has to say how tall it is before it is given up on.
    public var patience = Duration.seconds(10)
    private var shown: (html: String, files: PageFiles)?
    /// How many times the page has been handed over and not yet begun to load: twice,
    /// when the appearance changes before the first has begun.
    private var awaited = 0
    private var deadline: Task<Void, Never>?
    /// How much taller than its frame the page last said it was.
    private var lastOver = 0.0
    /// A height not yet passed on, and the wait before it is.
    private var wanted: CGFloat?
    private var passing: Task<Void, Never>?
    private var lastPassed = ContinuousClock.now - .seconds(1)

    override public init() {
        super.init()
        #if os(iOS)
        // The phone's own player is a window of its own, which becomes the key one.
        keyWatch = NotificationCenter.default.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            let window = note.object as? UIWindow
            MainActor.assumeIsolated {
                guard let self, let view = self.view, let ours = view.window, window !== ours else { return }
                self.bringBack(view)
            }
        }
        #endif
    }

    /// Whether the window the page is in is showing, in front, with nothing over it. Each
    /// app says; with nothing said, it is not.
    open func windowShows() -> Bool { false }

    /// The page has come to fit its frame, so scrolling over it is the chat's, or not.
    open func fitsChanged(_ fits: Bool) {}

    /// Loads the page, or loads it again when it has changed: the app's colours are
    /// part of it, and change with the appearance.
    public func show(_ html: String, besides files: PageFiles = PageFiles(), in view: WKWebView) {
        guard shown?.html != html || shown?.files != files else { return }
        shown = (html, files)
        shownCount += 1
        awaited += 1
        lastOver = 0
        // Our own script, with the files this page is given, ready before it loads.
        let controller = view.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: PageKeeping.watching(besides: files), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: PageKeeping.world))
        // And `window.hermes.send`, for the page's own scripts.
        if supportsChat {
            controller.addUserScript(WKUserScript(source: PageKeeping.speaking, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        view.loadHTMLString(html, baseURL: nil)
        // A page whose script never lets it finish loading says nothing, ever.
        deadline?.cancel()
        deadline = Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            if !Task.isCancelled { self?.tell(.ended) }
        }
    }

    public func stop() {
        deadline?.cancel()
        passing?.cancel()
        tell = { _ in }
        sends = nil
        stopped = true
        #if os(iOS)
        bringingBack?.cancel()
        if let keyWatch { NotificationCenter.default.removeObserver(keyWatch) }
        keyWatch = nil
        #endif
    }

    /// Whether what the page sends now would be seen: the frame still here, its line in
    /// the clear part of the chat, and its window showing, in front, with nothing over it.
    public func canShowLine() -> Bool {
        guard !stopped else { return false }
        if let seen { return seen() }
        guard lineInSight, view != nil else { return false }
        return windowShows()
    }

    /// Whether all of the page shows, so the chat takes scrolling up and down: against the
    /// height its frame is held at, while it is held.
    private func refit() {
        guard let asked else { return }
        fitsChanged(asked.height <= Double(heldAt.map { min($0, asked.frame) } ?? asked.frame))
    }

    /// Asks `canShowLine` later, for the page as it is now and no other.
    private func stillSeen() -> @MainActor () -> Bool {
        let count = shownCount
        return { [weak self] in self.map { $0.shownCount == count && $0.canShowLine() } ?? false }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let address = action.request.url?.absoluteString ?? ""
        if action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload {
            // The page itself, which was handed over as words and so comes from nowhere.
            if awaited > 0, action.navigationType == .other, address == "about:blank" {
                awaited -= 1
                return .allow
            }
            // To another place in the same page. Not loading it again, which would
            // leave it empty: the page was words, and has no address to load from.
            if address.hasPrefix("about:blank#"), action.navigationType == .linkActivated || action.navigationType == .other { return .allow }
        }
        return .cancel
    }

    /// A new window is never made.
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }

    public func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        .deny
    }

    #if os(iOS)
    /// No menu for a link or a picture held down: it would offer to open, share or save
    /// what the page points at.
    public func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? {
        nil
    }

    /// No file is ever handed to a page. Left unanswered, iOS would show its own picker (a
    /// Mac shows none).
    @available(iOS 18.4, *)
    public func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        nil
    }
    #endif

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        tell(.ended)
    }

    public nonisolated static func isOnTheWeb(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false
    }

    /// What our own script says of the page. The page's scripts cannot say it.
    public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let said = message.body as? [String: Any] else { return }
        if let height = said["height"] as? Double, let frame = said["frame"] as? Double, height.isFinite, frame.isFinite {
            deadline?.cancel()
            // A page laid out by the height of its frame is taller than it by the same
            // amount however tall the frame is made. Given what it asks once, it asks
            // again, and is not given it twice running, or it would grow without end.
            let over = height - frame
            let asksAgain = over > 0 && abs(over - lastOver) < 1
            lastOver = over
            // All of it shows, at the height the frame is about to have, or it does
            // not and the page scrolls.
            let next = asksAgain ? frame : min(max(height, 20), PageKeeping.tallest)
            asked = (height, next)
            if view == nil { view = message.webView }
            refit()
            if !asksAgain { pass(next) }
        }
        if said["missed"] as? Bool == true { tell(.partMissing) }
        #if os(iOS)
        if let whole = said["wholeScreen"] as? Bool {
            bringingBack?.cancel()
            if whole, let webView = message.webView { bringBack(webView) }
        }
        #endif
        // Something marked to send was clicked.
        if let words = said["send"] as? String, case .success(let words) = admit(words), let sends {
            let seen = stillSeen()
            Task { _ = await sends(words, seen) }
        }
        // A link the person clicked, or pressed Return on: once for each time they
        // did, and only to the web.
        if let link = said["open"] as? String, let url = URL(string: link), Self.isOnTheWeb(url) { opens(url) }
    }

    /// `window.hermes.send`, from the page's own scripts: whatever they say, only words,
    /// and answered only with whether it went.
    public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame else { return replyHandler(Self.refusal("undelivered"), nil) }
        switch admit(message.body) {
        case .failure(let refusal): replyHandler(refusal.ack, nil)
        case .success(let words):
            guard let sends else { return replyHandler(Self.refusal("undelivered"), nil) }
            let seen = stillSeen()
            Task { replyHandler(await sends(words, seen) ? ["ok": true] : Self.refusal("undelivered"), nil) }
        }
    }

    public struct Refusal: Error, @unchecked Sendable {
        public let ack: [String: Any]
    }

    private static func refusal(_ error: String, _ more: [String: Any] = [:]) -> [String: Any] {
        more.merging(["ok": false, "error": error]) { _, ours in ours }
    }

    /// Words a page could have sent (`PageWords.mayBeSent`).
    public nonisolated static func mayBeSent(_ words: String) -> Bool { PageWords.mayBeSent(words) }

    /// Whether the page may send `body` now, and if so the words, trimmed: words a page
    /// may send, from a page that can send just now and be seen to (`canShowLine`), and one a second at most
    /// in the whole app. Decided at once, in the order the pages spoke.
    public func admit(_ body: Any) -> Result<String, Refusal> {
        guard let raw = body as? String else { return .failure(Refusal(ack: Self.refusal("invalid"))) }
        let words = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if words.utf16.count > Self.longest { return .failure(Refusal(ack: Self.refusal("too_long", ["maxLength": Self.longest]))) }
        guard Self.mayBeSent(words) else { return .failure(Refusal(ack: Self.refusal("invalid"))) }
        guard sends != nil, canShowLine() else { return .failure(Refusal(ack: Self.refusal("undelivered"))) }
        let now = ContinuousClock.now
        if let last = Self.lastSent, now - last < Self.gap {
            let wait = Self.gap - (now - last)
            return .failure(Refusal(ack: Self.refusal("throttled", ["retryAfterMs": Int((wait / .milliseconds(1)).rounded(.up))])))
        }
        Self.lastSent = now
        return .success(words)
    }

    /// Passes a height on, at most ten times a second: the chat is laid out again for
    /// each, and a page may change its height as often as it likes.
    private func pass(_ height: CGFloat) {
        wanted = height
        guard passing == nil else { return }
        let wait = max(.zero, .milliseconds(100) - (ContinuousClock.now - lastPassed))
        passing = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled, let height = wanted else { return }
            passing = nil
            wanted = nil
            lastPassed = .now
            tell(.height(height))
        }
    }
}
