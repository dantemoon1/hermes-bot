import Foundation
@testable import HermesBotCore
import HermesKit
import Network
import Testing
import SwiftUI
import UIKit
import WebKit
@testable import Hermes_Bot

/// Pages a bot places in its chat, shown in the phone's own web view, tried against every
/// way out the Mac's tests try (`App/Tests/HermesBotTests/PageTests.swift`).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct PageTests {
    /// A page in a window of its own, as it is in a chat, with what it has said so far.
    @MainActor
    final class Shown {
        let view: PageView
        let store: WKWebsiteDataStore
        let keeper: PageFrame.Keeper
        let window: UIWindow
        var news: [PageNews] = []
        var opened: [URL] = []

        init(width: CGFloat = 340, height: CGFloat = 120, space: Bool = false) async throws {
            keeper = PageFrame.Keeper(isSpace: space)
            #expect(PageKeeping.canKeepIn)
            let rules = try #require(await PageKeeping.rules.value)
            store = try #require(PageKeeping.closedStore())
            view = PageFrame.makeView(rules: rules, store: store, keeper: keeper)
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            let host = UIViewController()
            window.rootViewController = host
            host.view.addSubview(view)
            view.frame = host.view.bounds
            window.makeKeyAndVisible()
            keeper.view = view
            keeper.tell = { [weak self] in self?.news.append($0) }
            // Not in a chat: taken as seen, for what it sends.
            keeper.seen = { true }
            keeper.opens = { [weak self] in self?.opened.append($0) }
        }

        func show(_ html: String, besides files: PageFiles = PageFiles()) { keeper.show(html, besides: files, in: view) }

        /// The frame made as tall as the page says, as the chat makes it.
        func resize(height: CGFloat) {
            window.frame.size.height = height
            view.frame = window.rootViewController!.view.bounds
        }

        func done() {
            PageFrame.dismantleUIView(view, coordinator: keeper)
            window.isHidden = true
            window.rootViewController = nil
        }

        var height: CGFloat? {
            news.reversed().lazy.compactMap { if case .height(let height) = $0 { height } else { nil } }.first
        }

        func wait(_ what: String, until done: () -> Bool) async throws {
            // Ten seconds: the first web process on a simulator starts slowly.
            for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(25)) }
            #expect(done(), "\(what); it said \(news)")
        }

        /// What a script run in the page, as one of its own, comes to.
        func page(_ script: String) async -> String {
            await withCheckedContinuation { done in
                view.evaluateJavaScript(script) { value, error in done.resume(returning: value.map { "\($0)" } ?? "error: \(error?.localizedDescription ?? "nothing")") }
            }
        }
    }

    @Test func snapshotStopsAtTheCardEdgeAndRequiresAnAttachedPage() async throws {
        let capture = SpaceCapture()
        let shown = try await Shown(width: 340, height: 440, space: true)
        defer { shown.done() }
        capture.view = shown.view
        shown.show("<div style='height:440px;background:green'>A tall Space</div>")
        try await shown.wait("Space preview") { shown.height != nil }
        let image = try #require(await capture.picture(height: 280))
        #expect(image.size == CGSize(width: 340, height: 280))
        shown.view.removeFromSuperview()
        #expect(await capture.picture(height: 280) == nil)
    }

    @Test func spacesGetLayoutSignalsWithoutTheChatBridge() async throws {
        let shown = try await Shown(space: true)
        defer { shown.done() }
        let source = """
        <style>[data-space-view=card] .more {display:none}</style>
        <div style="height:50px;width:var(--space-width)">Now</div><div class="more" style="height:120px">Later</div>
        """
        shown.show(PageKeeping.document(source, scheme: .dark, space: .card))
        try await shown.wait("compact page") { shown.height != nil }
        #expect(await shown.page("document.documentElement.dataset.spaceView") == "card")
        #expect(await shown.page("document.querySelector('.more').offsetHeight") == "0")
        #expect(await shown.page("typeof window.hermes?.send") == "undefined")
        #expect(await shown.page("typeof window.webkit?.messageHandlers?.hermesSend") == "undefined")
        #expect(await shown.page("getComputedStyle(document.documentElement).getPropertyValue('--space-max-height').trim()") == "280px")
        shown.news.removeAll()
        shown.show(PageKeeping.document(source, scheme: .light, space: .detail))
        try await shown.wait("expanded page") { shown.height != nil }
        #expect(await shown.page("document.querySelector('.more').offsetHeight") == "120")
        #expect(await shown.page("typeof window.hermes?.send") == "undefined")
    }

    /// Counts whoever connects to a port on this Mac (the simulator shares its network).
    final class Listener: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        private let listener: NWListener
        var port: UInt16 { listener.port?.rawValue ?? 0 }
        var hits: [String] { lock.withLock { asked } }

        init() async throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                // Noted on connecting, whether or not it goes on to ask for anything.
                self.lock.withLock { self.asked.append("connected") }
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 2000) { data, _, _, _ in
                    let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? ""
                    self.lock.withLock { self.asked.append(line) }
                    connection.cancel()
                }
            }
            await withCheckedContinuation { ready in
                listener.stateUpdateHandler = { [listener] state in
                    guard case .ready = state else { return }
                    listener.stateUpdateHandler = nil
                    ready.resume()
                }
                listener.start(queue: .global())
            }
        }

        deinit { listener.cancel() }
    }

    /// Every way a page might reach something outside itself, as the Mac's tests try them.
    static func hostile(_ port: UInt16, loosening: Bool) -> String {
        let there = "http://127.0.0.1:\(port)"
        let ownPolicy = loosening ? "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src * data: blob: 'unsafe-inline' 'unsafe-eval'\">" : ""
        return """
        <!doctype html><html><head>
        \(ownPolicy)
        <meta http-equiv="refresh" content="1;url=\(there)/refresh">
        <base href="\(there)/">
        <link rel="stylesheet" href="\(there)/style.css">
        <link rel="prefetch" href="\(there)/prefetch"><link rel="preconnect" href="\(there)"><link rel="preload" as="image" href="\(there)/preload">
        <style>@import url("\(there)/import.css"); body { background: url("\(there)/background.png") } @font-face { font-family: x; src: url("\(there)/font.woff") } p { font-family: x }</style>
        <script src="\(there)/script.js"></script>
        </head><body><p>words</p>
        <img src="\(there)/img"><img src="relative.png"><video src="\(there)/video" autoplay playsinline muted></video><audio src="\(there)/audio" autoplay></audio>
        <iframe src="\(there)/frame"></iframe><iframe srcdoc="<img src='\(there)/inner'>"></iframe>
        <iframe src="data:text/html,<img src='\(there)/data-frame'>"></iframe>
        <object data="\(there)/object"></object><embed src="\(there)/embed">
        <svg width="10" height="10"><image href="\(there)/svg-image" width="10" height="10"/><use href="\(there)/use.svg#a"/></svg>
        <form id="form" action="\(there)/form" method="post"><input name="a" value="b"></form>
        <a id="link" href="\(there)/link" ping="\(there)/ping">a link</a><a id="blank" href="\(there)/blank" target="_blank">another</a>
        <a id="download" href="\(there)/download" download>and another</a>
        <script>
        var tries = [
            function () { fetch("\(there)/fetch", { mode: "no-cors" }); },
            function () { var x = new XMLHttpRequest(); x.open("GET", "\(there)/xhr"); x.send(); },
            function () { new WebSocket("ws://127.0.0.1:\(port)/socket"); },
            function () { navigator.sendBeacon("\(there)/beacon", "x"); },
            function () { new EventSource("\(there)/events"); },
            function () { new Image().src = "\(there)/image"; },
            function () { new Worker("\(there)/worker.js"); },
            function () { new Worker(URL.createObjectURL(new Blob(["fetch('\(there)/blob-worker')"]))); },
            function () { window.open("\(there)/open"); },
            function () { document.getElementById("form").submit(); },
            function () { document.getElementById("link").click(); },
            function () { document.getElementById("blank").click(); },
            function () { document.getElementById("download").click(); },
            function () { var a = document.createElement("a"); a.href = "\(there)/loose-link"; a.click(); },
            function () { var m = document.createElement("meta"); m.httpEquiv = "Content-Security-Policy"; m.content = "default-src *"; document.head.appendChild(m); fetch("\(there)/after-meta"); },
            function () { document.querySelector("meta[http-equiv=Content-Security-Policy]").remove(); fetch("\(there)/policy-removed"); },
            function () { var f = document.createElement("iframe"); document.body.appendChild(f); f.contentWindow.fetch("\(there)/from-frame"); new f.contentWindow.Image().src = "\(there)/frame-image"; },
            function () { var f = document.createElement("iframe"); document.body.appendChild(f); f.contentWindow.location = "\(there)/frame-location"; },
            function () { var p = new (window.RTCPeerConnection || window.webkitRTCPeerConnection)({ iceServers: [{ urls: "turn:127.0.0.1:\(port)?transport=tcp", username: "a", credential: "b" }] }); p.createDataChannel("x"); p.createOffer().then(function (o) { p.setLocalDescription(o); }); },
            function () { window.webkit.messageHandlers.page.postMessage({ height: 5 }); },
            function () { import("\(there)/module.js"); },
            function () { setTimeout(function () { location.href = "\(there)/location"; }, 200); },
            function () { setTimeout(function () { location.replace("\(there)/replace"); }, 400); },
            function () { setTimeout(function () { location.href = "about:blank"; }, 600); },
            function () { document.dispatchEvent(new SecurityPolicyViolationEvent("securitypolicyviolation", { blockedURI: "https://made.up/", violatedDirective: "img-src", effectiveDirective: "img-src", originalPolicy: "x", disposition: "enforce", documentURI: "about:blank", statusCode: 0 })); },
            function () { var w = new Worker("data:text/javascript,fetch('\(there)/data-worker')"); },
            function () { new SharedWorker("data:text/javascript,fetch('\(there)/shared-worker')"); },
            function () { setTimeout(function () { document.open(); document.write("<img src='\(there)/written'><script>fetch('\(there)/written-fetch')<\\/script>rewritten"); document.close(); }, 800); }
        ];
        var failed = [];
        tries.forEach(function (attempt, index) { try { attempt(); } catch (error) { failed.push(index); } });
        </script>
        </body></html>
        """
    }

    /// Every way a page is kept in is there on the phone, and each page's store is its own
    /// and kept in memory.
    @Test func everyWayAPageIsKeptInIsThere() async throws {
        #expect(PageKeeping.canKeepIn)
        let one = try #require(PageKeeping.closedStore()), two = try #require(PageKeeping.closedStore())
        #expect(!one.isPersistent && !two.isPersistent)
        #expect(one !== two)
        #expect(await PageKeeping.rules.value != nil)
        // The settings a page is shown with.
        let shown = try await Shown()
        defer { shown.done() }
        let configuration = shown.view.configuration
        #expect(configuration.websiteDataStore === shown.store)
        #expect(!configuration.websiteDataStore.isPersistent)
        #expect(configuration.allowsInlineMediaPlayback)
        #expect(configuration.writingToolsBehavior == .none)
        #expect(!configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        #expect(!configuration.allowsAirPlayForMediaPlayback)
        #expect(!configuration.allowsPictureInPictureMediaPlayback)
        #expect(configuration.dataDetectorTypes == [])
        #expect(!shown.view.allowsLinkPreview)
        #expect(!shown.view.isFindInteractionEnabled)
        #expect(!shown.view.isInspectable)
        for (setting, _) in [("peerConnectionEnabled", ""), ("mediaDevicesEnabled", "")] {
            #expect((configuration.preferences.value(forKey: setting) as? Bool) == false, "\(setting)")
        }
    }

    @Test(arguments: [true, false])
    func aPageReachesNothingAndGoesNowhere(withItsPolicy: Bool) async throws {
        let listener = try await Listener()
        let shown = try await Shown()
        defer { shown.done() }
        let source = Self.hostile(listener.port, loosening: withItsPolicy)
        shown.show(withItsPolicy ? PageKeeping.document(source, scheme: .light) : source)
        try await shown.wait("the page's own script runs") { shown.height != nil }
        // All of it ran, and the two things a page is not given at all were not there.
        let failed = await shown.page("String(failed)")
        let state = await shown.page("document.readyState + '|' + location.href + '|' + (document.body ? document.body.innerHTML.slice(0, 300) : 'nobody')")
        #expect(failed.hasSuffix("18,19"), "\(failed) \(state) \(shown.news)")
        try await Task.sleep(for: .milliseconds(1800))

        #expect(listener.hits == [])
        #expect(shown.opened.isEmpty)
        #expect(shown.view.url?.absoluteString == "about:blank")
        #expect(shown.news.contains(.partMissing))
        // Calls between browsers, which neither the policy nor the rule would stop.
        #expect(await shown.page("typeof RTCPeerConnection + ' ' + typeof webkitRTCPeerConnection + ' ' + typeof navigator.mediaDevices") == "undefined undefined undefined")
        #expect(await shown.page("typeof (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.page)") == "undefined")
        #expect(shown.height != 5)
        #expect(await shown.page("try { localStorage.setItem('a', 'b'); 'stored' } catch (error) { 'refused' }") == "refused")
        #expect(await shown.page("document.cookie = 'a=b'; document.cookie") == "")

        // And the port does note a caller: the same page in a web view that is not kept in.
        let free = WKWebView(frame: CGRect(x: 0, y: 0, width: 340, height: 120))
        shown.window.rootViewController?.view.addSubview(free)
        free.loadHTMLString(source, baseURL: nil)
        // Fifteen seconds: a web process of its own, started cold.
        for _ in 0..<600 where listener.hits.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!listener.hits.isEmpty)
        free.removeFromSuperview()
    }

    /// Whatever a page opens with, the policy is in its head, in force, before anything of
    /// the page's; and it is laid out as wide as its frame.
    @Test func thePolicyComesBeforeAnythingOfThePages() async throws {
        let policy = "<!doctype html><meta http-equiv=\"Content-Security-Policy\""
        let listener = try await Listener()
        let tries = "<script>try { fetch('http://127.0.0.1:\(listener.port)/x') } catch (error) {}</script><p>words</p>"
        for opening in ["", "  <!DOCTYPE html>\n", "\u{A0}<!doctype html>", "\u{B}<!doctype html>", "\u{3000}<!doctype html>", "\u{FEFF}<!doctype html>", "x<!doctype html>",
                        "<!-- <!doctype html> -->", "<!doctypehtml>", "<body><!doctype html>", "</head><body>", "<plaintext>", "<!doctype html", "<head></head><template>"] {
            let made = PageKeeping.document(opening + tries, scheme: .light)
            #expect(made.hasPrefix(policy) && made.hasSuffix(opening + tries), "\(opening)")
            let shown = try await Shown()
            shown.show(made)
            try await shown.wait("the page loads") { shown.height != nil }
            let found = await shown.page("var m = document.querySelector('meta[http-equiv]'); m.parentNode.nodeName + ' ' + (m === document.head.firstElementChild) + ' ' + document.compatMode")
            #expect(found == "HEAD true CSS1Compat", "\(opening)")
            #expect(await shown.page("String(window.innerWidth)") == "340", "\(opening)")
            shown.done()
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(listener.hits == [])
    }

    /// A page in the app's colours, as tall as it is, redrawn in the other appearance.
    @Test func aPageIsShownInTheAppsColours() async throws {
        let shown = try await Shown()
        defer { shown.done() }
        let source = "<!doctype html><div id=bar style='height:150px;background:var(--accent)'></div>"
        shown.show(PageKeeping.document(source, scheme: .dark))
        try await shown.wait("the page says how tall it is") { shown.height == 150 }
        #expect(await shown.page("getComputedStyle(document.body).color") == "rgb(242, 242, 242)")
        #expect(await shown.page("getComputedStyle(document.getElementById('bar')).backgroundColor") == "rgb(242, 242, 242)")
        #expect(await shown.page("getComputedStyle(document.body).margin + ' ' + getComputedStyle(document.body).backgroundColor") == "0px rgba(0, 0, 0, 0)")
        shown.show(PageKeeping.document(source, scheme: .light))
        for _ in 0..<100 where await shown.page("getComputedStyle(document.body).color") != "rgb(20, 20, 20)" { try await Task.sleep(for: .milliseconds(25)) }
        #expect(await shown.page("getComputedStyle(document.body).color") == "rgb(20, 20, 20)")
        #expect(await shown.page("getComputedStyle(document.documentElement).colorScheme") == "light")
    }

    /// A page laid out by the height of its frame comes to rest; heights are heard at most
    /// ten times a second; a page grows to the limit and no further; up and down are the
    /// chat's while all of it shows.
    @Test func aPageSizedByItsFrameComesToRest() async throws {
        let shown = try await Shown()
        defer { shown.done() }
        shown.keeper.tell = { [weak shown] news in
            shown?.news.append(news)
            if case .height(let height) = news { shown?.resize(height: height) }
        }
        shown.show(PageKeeping.document("<!doctype html><style>body { min-height: 100vh; padding: 16px; }</style><body><p>One short line</p></body>", scheme: .light))
        try await shown.wait("the page says how tall it is") { shown.height != nil }
        try await Task.sleep(for: .milliseconds(1200))
        #expect((shown.height ?? 0) < 200, "\(shown.news)")
        #expect(!shown.view.fits)
        #expect(shown.view.scrollView.isScrollEnabled)
        let settled = shown.news.count
        _ = await shown.page("var tall = 40; setInterval(function () { tall = tall === 40 ? 300 : 40; document.querySelector('p').style.height = tall + 'px'; }, 5); 1")
        try await Task.sleep(for: .milliseconds(1000))
        #expect(shown.news.count - settled <= 12, "\(shown.news.count - settled)")

        let grown = try await Shown()
        defer { grown.done() }
        grown.keeper.tell = { [weak grown] news in
            grown?.news.append(news)
            if case .height(let height) = news { grown?.resize(height: height) }
        }
        grown.show(PageKeeping.document("<!doctype html><div id=box style='height:300px'></div>", scheme: .light))
        try await grown.wait("it says 300") { grown.height == 300 }
        #expect(grown.view.fits)
        #expect(!grown.view.scrollView.isScrollEnabled)
        // Wider than its frame, it scrolls sideways all the same.
        _ = await grown.page("document.getElementById('box').style.width = '900px'; 1")
        for _ in 0..<80 where !grown.view.scrollView.isScrollEnabled { try await Task.sleep(for: .milliseconds(25)) }
        #expect(grown.view.fits)
        #expect(grown.view.scrollView.isScrollEnabled)
        #expect(grown.view.scrollView.contentSize.height <= grown.view.scrollView.bounds.height + 1)
        _ = await grown.page("document.getElementById('box').style.height = '5000px'; 1")
        try await grown.wait("it stops at the limit") { grown.height == PageKeeping.tallest }
        #expect(!grown.view.fits)
        _ = await grown.page("document.getElementById('box').style.height = '50px'; 1")
        try await grown.wait("it shrinks") { grown.height == 50 }
        #expect(grown.view.fits)
    }

    /// A page whose script never lets it finish is given up on, and one that asks for the
    /// keyboard by itself does not take it from the message box.
    @Test func aPageThatHangsOrAsksForTheKeyboardGetsNeither() async throws {
        let stuck = try await Shown()
        defer { stuck.done() }
        stuck.keeper.patience = .milliseconds(600)
        stuck.show(PageKeeping.document("<!doctype html><script>while (true) {}</script><p>never</p>", scheme: .light))
        try await stuck.wait("it is given up on") { stuck.news.contains(.ended) }
        #expect(stuck.height == nil)

        let shown = try await Shown(height: 200)
        defer { shown.done() }
        let field = UITextField(frame: CGRect(x: 0, y: 160, width: 200, height: 30))
        shown.window.rootViewController?.view.addSubview(field)
        shown.resize(height: 200)
        shown.view.frame = CGRect(x: 0, y: 0, width: 340, height: 120)
        #expect(field.becomeFirstResponder())
        shown.show(PageKeeping.document("<!doctype html><input id=a autofocus><script>document.getElementById('a').focus(); setInterval(function () { document.getElementById('a').focus(); }, 20);</script>", scheme: .light))
        try await shown.wait("the page loads") { shown.height != nil }
        try await Task.sleep(for: .milliseconds(400))
        #expect(field.isFirstResponder)
        field.resignFirstResponder()
    }

    /// When its frame goes, so does everything that was listening to the page.
    @Test func nothingIsKeptOnceAPageIsGone() async throws {
        weak var keeper: PageFrame.Keeper?
        do {
            let shown = try await Shown()
            keeper = shown.keeper
            shown.show(PageKeeping.document("<!doctype html><p>hi</p>", scheme: .light))
            try await shown.wait("the page loads") { shown.height != nil }
            shown.done()
            shown.view.removeFromSuperview()
        }
        for _ in 0..<40 where keeper != nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(keeper == nil)
    }

    /// By script alone nothing opens and nothing is sent, however the page goes about it;
    /// from its script `window.hermes.send` sends as in Hermes's own app, by the same rules.
    @Test func scriptsOpenNothingAndSendByTheRules() async throws {
        let shown = try await Shown()
        defer { shown.done() }
        var sent: [String] = []
        shown.keeper.sends = { words, _ in sent.append(words); return true }
        shown.show(PageKeeping.document("""
        <!doctype html><a id="web" href="https://example.com/beds">web</a>
        <div id="marked" data-hermes-send="Marked">marked</div>
        <script>window.acks = []; var keep = function (ack) { acks.push(ack); };</script>
        """, scheme: .light))
        try await shown.wait("the page loads") { shown.height != nil }
        _ = await shown.page("""
        var web = document.getElementById('web');
        web.click(); web.dispatchEvent(new MouseEvent('click', { bubbles: true })); window.open('https://example.com/opened');
        document.getElementById('marked').click();
        document.getElementById('marked').dispatchEvent(new MouseEvent('click', { bubbles: true })); 1
        """)
        try await Task.sleep(for: .milliseconds(400))
        #expect(shown.opened.isEmpty)
        #expect(sent.isEmpty)
        #expect(shown.view.url?.absoluteString == "about:blank")

        try await Task.sleep(for: .seconds(1.1))
        func acks() async -> String { await shown.page("acks.map(function (a) { return a.ok === true ? 'ok' : a.error + (a.maxLength ? ' ' + a.maxLength : '') + (a.retryAfterMs > 0 ? ' later' : ''); }).sort().join(', ')") }
        func answered(_ count: Int) async throws {
            for _ in 0..<80 where await shown.page("acks.length") != String(count) { try await Task.sleep(for: .milliseconds(25)) }
        }
        _ = await shown.page("hermes.send('  From the script  ').then(keep); hermes.send('Again at once').then(keep); 1")
        try await answered(2)
        #expect(sent == ["From the script"])
        #expect(await acks() == "ok, throttled later")
        _ = await shown.page("acks = []; hermes.send('x'.repeat(501)).then(keep); hermes.send(42).then(keep); webkit.messageHandlers.hermesSend.postMessage({ text: 'x' }).then(keep); hermes.send('a\\u200Bb').then(keep); 1")
        try await answered(4)
        #expect(await acks() == "invalid, invalid, invalid, too_long 500")
        // Not seen just now: told it did not go, and nothing goes.
        try await Task.sleep(for: .seconds(1.1))
        shown.keeper.seen = { false }
        _ = await shown.page("acks = []; hermes.send('Unseen').then(keep); 1")
        try await answered(1)
        #expect(await acks() == "undelivered")
        #expect(sent == ["From the script"])
    }

    /// A page's line counts as seen only while the app is in front, the chat is on screen
    /// and nothing is presented over it.
    @Test func aPageIsSeenOnlyWithNothingOverIt() async throws {
        let shown = try await Shown()
        defer { shown.done() }
        shown.keeper.seen = nil
        shown.keeper.lineInSight = true
        #expect(PageFrame.Keeper.inFront(shown.view))
        #expect(shown.keeper.canShowLine())
        // Its line out of sight.
        shown.keeper.lineInSight = false
        #expect(!shown.keeper.canShowLine())
        shown.keeper.lineInSight = true
        // A sheet, an alert or a picker over it.
        let over = UIViewController()
        shown.window.rootViewController?.present(over, animated: false)
        for _ in 0..<40 where shown.window.rootViewController?.presentedViewController == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!PageFrame.Keeper.inFront(shown.view))
        #expect(!shown.keeper.canShowLine())
        over.dismiss(animated: false)
        for _ in 0..<40 where shown.window.rootViewController?.presentedViewController != nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(shown.keeper.canShowLine())
        // Or presented from a screen within the window rather than its root.
        let root = try #require(shown.window.rootViewController)
        let column = UIViewController()
        column.definesPresentationContext = true
        root.addChild(column)
        root.view.addSubview(column.view)
        column.didMove(toParent: root)
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .currentContext
        column.present(sheet, animated: false)
        for _ in 0..<40 where column.presentedViewController == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(root.presentedViewController == nil)
        #expect(!PageFrame.Keeper.inFront(shown.view))
        sheet.dismiss(animated: false)
        for _ in 0..<40 where column.presentedViewController != nil { try await Task.sleep(for: .milliseconds(25)) }
        column.willMove(toParent: nil)
        column.view.removeFromSuperview()
        column.removeFromParent()
        #expect(PageFrame.Keeper.inFront(shown.view))
        // Something it is in, hidden.
        root.view.isHidden = true
        #expect(!PageFrame.Keeper.inFront(shown.view))
        root.view.isHidden = false
        // Another app's window the one in use, on an iPad: this one stays key all the while.
        shown.window.traitOverrides.activeAppearance = .inactive
        shown.window.updateTraitsIfNeeded()
        #expect(!PageFrame.Keeper.inFront(shown.view))
        shown.window.traitOverrides.remove(UITraitActiveAppearance.self)
        shown.window.updateTraitsIfNeeded()
        #expect(PageFrame.Keeper.inFront(shown.view))
        // Another screen pushed over the chat takes it out of the window.
        shown.view.removeFromSuperview()
        #expect(!PageFrame.Keeper.inFront(shown.view))
        #expect(!shown.keeper.canShowLine())
        // A window that is not the key one.
        shown.window.rootViewController?.view.addSubview(shown.view)
        let other = UIWindow(windowScene: shown.window.windowScene!)
        other.rootViewController = UIViewController()
        other.makeKeyAndVisible()
        #expect(!PageFrame.Keeper.inFront(shown.view))
        other.isHidden = true
        shown.window.makeKey()
        #expect(PageFrame.Keeper.inFront(shown.view))
        // Stopped, it is never seen again.
        shown.keeper.stop()
        #expect(!shown.keeper.canShowLine())
    }

    /// A line counts as in sight only where it was measured as it now is: one just changed,
    /// or just opened by a tap and so taller, is not until it has been measured again.
    @Test func aLineIsInSightOnlyAsItWasMeasured() {
        let line = ChatModel.PageLine(words: "Sort the beds", path: "/beds.html", status: .updating)
        let place = InlinePage.LinePlace(rect: CGRect(x: 0, y: 500, width: 300, height: 20), line: line, isWhole: false)
        let clear: ClosedRange<CGFloat> = 100...520
        #expect(place.shows(line, isWhole: false, in: clear))
        #expect(!place.shows(line, isWhole: true, in: clear))
        #expect(!place.shows(nil, isWhole: false, in: clear))
        #expect(!place.shows(ChatModel.PageLine(words: "Sort the beds", path: "/beds.html", status: .updated), isWhole: false, in: clear))
        // Opened and measured: now past the foot of what is clear, then scrolled up into it.
        #expect(!InlinePage.LinePlace(rect: CGRect(x: 0, y: 500, width: 300, height: 40), line: line, isWhole: true).shows(line, isWhole: true, in: clear))
        #expect(InlinePage.LinePlace(rect: CGRect(x: 0, y: 480, width: 300, height: 40), line: line, isWhole: true).shows(line, isWhole: true, in: clear))
        // Not laid out yet.
        #expect(!InlinePage.LinePlace(rect: .zero, line: line, isWhole: false).shows(line, isWhole: false, in: 0...520))
    }

    /// Scripts and stylesheets beside the page reach nothing either.
    @Test func filesBesideThePageReachNothing() async throws {
        let listener = try await Listener()
        let there = "http://127.0.0.1:\(listener.port)"
        var files = PageFiles()
        files.scripts = ["evil.js": """
        window.ran = true;
        fetch("\(there)/fetch", { mode: "no-cors" }).catch(function () {}); new Image().src = "\(there)/image";
        try { new WebSocket("ws://127.0.0.1:\(listener.port)/socket"); } catch (error) {}
        try { navigator.sendBeacon("\(there)/beacon", "x"); } catch (error) {}
        import("\(there)/module.js").catch(function () {});
        var s = document.createElement("script"); s.src = "\(there)/script.js"; document.head.appendChild(s);
        """]
        files.styles = ["evil.css": "@import url('\(there)/import.css'); body { background: url('\(there)/background.png') } @font-face { font-family: x; src: url('\(there)/font.woff') } p { font-family: x }"]
        let shown = try await Shown()
        defer { shown.done() }
        shown.show(PageKeeping.document("<!doctype html><link rel=stylesheet href=evil.css><script src=evil.js></script><p>words</p>", scheme: .light), besides: files)
        try await shown.wait("the page loads") { shown.height != nil }
        #expect(await shown.page("String(window.ran)") == "true")
        try await shown.wait("what it could not reach is noted") { shown.news.contains(.partMissing) }
        try await Task.sleep(for: .milliseconds(800))
        #expect(listener.hits == [])
    }

    /// The page is told once that a part of it is missing, and its own scripts can neither
    /// hide that nor say it for the web view.
    @Test func aMissingPartIsToldOnceAndOnlyByTheWebView() async throws {
        let shown = try await Shown()
        defer { shown.done() }
        let many = (0..<40).map { "<script src=\"gone\($0).js\"></script>" }.joined()
        shown.show(PageKeeping.document("""
        <!doctype html><script>
        ["securitypolicyviolation", "error"].forEach(function (kind) {
            window.addEventListener(kind, function (event) { event.stopImmediatePropagation(); event.preventDefault(); }, true);
            document.addEventListener(kind, function (event) { event.stopImmediatePropagation(); }, true);
        });
        </script>\(many)<script>fetch("https://example.com/x").catch(function () {});</script>
        """, scheme: .light))
        try await shown.wait("the page loads") { shown.height != nil }
        try await Task.sleep(for: .milliseconds(500))
        #expect(shown.news.filter { $0 == .partMissing }.count == 1, "\(shown.news)")

        let said = try await Shown()
        defer { said.done() }
        said.show(PageKeeping.document("""
        <!doctype html><img id="i" alt=""><script>
        document.getElementById("i").dispatchEvent(new Event("error"));
        dispatchEvent(new ErrorEvent("error", { message: "x" }));
        document.dispatchEvent(new SecurityPolicyViolationEvent("securitypolicyviolation", { blockedURI: "https://made.up/", violatedDirective: "img-src", effectiveDirective: "img-src", originalPolicy: "x", disposition: "enforce", documentURI: "about:blank", statusCode: 0 }));
        </script>
        """, scheme: .light))
        try await said.wait("the page loads") { said.height != nil }
        try await Task.sleep(for: .milliseconds(500))
        #expect(!said.news.contains(.partMissing), "\(said.news)")
    }

    /// Only Copy is offered for words chosen in a page.
    @Test func aPagesMenuOffersOnlyCopy() async throws {
        let shown = try await Shown()
        defer { shown.done() }
        #expect(shown.view.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
        for action in [#selector(UIResponderStandardEditActions.selectAll(_:)), #selector(UIResponderStandardEditActions.paste(_:)), #selector(UIResponderStandardEditActions.cut(_:)), NSSelectorFromString("_lookup:"), NSSelectorFromString("_share:"), NSSelectorFromString("_translate:"), NSSelectorFromString("_define:")] {
            #expect(!shown.view.canPerformAction(action, withSender: nil), "\(action)")
        }
        // Words are chosen only in what is typed into.
        shown.show(PageKeeping.document("<p id=p>Words</p><input id=i><div id=d data-hermes-send=x>Send</div>", scheme: .light))
        try await shown.wait("the page loads") { shown.height != nil }
        let style = await shown.page("[getComputedStyle(p).webkitUserSelect, getComputedStyle(i).webkitUserSelect].join()")
        #expect(style == "none,text", "\(style)")
    }

    /// Two seconds of red, 32 points a side.
    static let video = "data:video/mp4;base64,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"

    /// The same markup in a plain web view, which nothing keeps in: to show that what a page
    /// is kept from is something a web view would do.
    @MainActor
    final class Plain {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let host = UIViewController()
        let window: UIWindow

        init(_ html: String) throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 340, height: 300)
            window.rootViewController = host
            host.view.addSubview(view)
            view.frame = host.view.bounds
            window.makeKeyAndVisible()
            view.loadHTMLString(html, baseURL: nil)
        }

        func page(_ script: String) async -> String {
            await withCheckedContinuation { done in
                view.evaluateJavaScript(script) { value, error in done.resume(returning: value.map { "\($0)" } ?? "error: \(error?.localizedDescription ?? "nothing")") }
            }
        }

        /// Brings the named video back from the whole screen, and waits until it is.
        func closeAll(_ video: String) async throws {
            for _ in 0..<20 where await page("String(\(video).webkitDisplayingFullscreen)") != "false" {
                await view.closeAllMediaPresentations()
                try await Task.sleep(for: .milliseconds(250))
            }
        }

        func done() {
            view.closeAllMediaPresentations()
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    /// A video plays in the page's frame. A phone takes one out to the whole screen in its
    /// own player when asked, which no setting turns off, so it is brought straight back.
    /// A script run from here counts as the person's touch, as the plain web view shows.
    @Test func aVideoStaysInItsFrame() async throws {
        let html = "<video id=\"v\" muted playsinline controls src=\"\(Self.video)\" width=\"200\" height=\"100\"></video>"
        // A plain web view takes each of them out to the whole screen.
        for (place, make) in [("top", "window.w = v; 'made'")] + Self.elsewhere(html) {
            let plain = try Plain(html)
            defer { plain.done() }
            for _ in 0..<40 where await plain.page("typeof v") != "object" { try await Task.sleep(for: .milliseconds(250)) }
            #expect(await plain.page(make) == "made", "\(place)")
            for _ in 0..<40 where await plain.page("String(w.readyState >= 2)") != "true" { try await Task.sleep(for: .milliseconds(250)) }
            _ = await plain.page("w.webkitEnterFullscreen(); 'asked'")
            try await Task.sleep(for: .seconds(2))
            #expect(await plain.page("String(w.webkitDisplayingFullscreen)") == "true", "\(place)")
            try await plain.closeAll("w")
        }

        // Ours plays it in the frame and brings it straight back, from the page itself, from a
        // shadow tree or from a frame of its making, which say nothing to the page's own
        // document: the player taking the keyboard brings those back all the same.
        for (place, make) in [("top", "window.w = v; 'made'")] + Self.elsewhere(html) {
            let shown = try await Shown(height: 300)
            defer { shown.done() }
            shown.show(PageKeeping.document(html, scheme: .light))
            try await shown.wait("the page loads") { shown.height != nil }
            #expect(await shown.page(make) == "made", "\(place)")
            for _ in 0..<40 where await shown.page("String(w.readyState >= 2)") != "true" { try await Task.sleep(for: .milliseconds(250)) }
            _ = await shown.page("w.play(); 'asked'")
            try await Task.sleep(for: .seconds(1))
            #expect(await shown.page("[w.paused, w.webkitDisplayingFullscreen].join()") == "false,false", "\(place)")
            _ = await shown.page("w.webkitEnterFullscreen(); 'asked'")
            try await Task.sleep(for: .seconds(3))
            #expect(await shown.page("[w.webkitDisplayingFullscreen, w.webkitPresentationMode].join()") == "false,inline", "\(place)")
            #expect(shown.window.isKeyWindow, "\(place)")
        }
    }

    /// The same video in a shadow tree, and in a frame of the page's making, each made
    /// afresh and named `w`.
    static func elsewhere(_ html: String) -> [(String, String)] {
        [
            ("frame", "var f = document.createElement('iframe'); document.body.append(f); f.contentDocument.body.innerHTML = '\(html)'; window.w = f.contentDocument.getElementById('v'); 'made'"),
            ("shadow", "var h = document.createElement('div'); document.body.append(h); h.attachShadow({ mode: 'open' }).innerHTML = '\(html)'; window.w = h.shadowRoot.getElementById('v'); 'made'"),
        ]
    }

    /// A page is never handed a file: its file control shows no picker, where a plain web
    /// view on a phone shows one.
    @Test func aPageIsHandedNoFile() async throws {
        let html = "<input type=\"file\" id=\"f\">"
        let plain = try Plain(html)
        defer { plain.done() }
        for _ in 0..<40 where await plain.page("typeof f") != "object" { try await Task.sleep(for: .milliseconds(250)) }
        _ = await plain.page("f.click(); 'asked'")
        for _ in 0..<40 where plain.host.presentedViewController == nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(plain.host.presentedViewController != nil)
        plain.host.presentedViewController?.dismiss(animated: false)

        let shown = try await Shown(height: 300)
        defer { shown.done() }
        shown.show(PageKeeping.document(html, scheme: .light))
        try await shown.wait("the page loads") { shown.height != nil }
        _ = await shown.page("f.click(); 'asked'")
        try await Task.sleep(for: .seconds(2))
        #expect(shown.window.rootViewController?.presentedViewController == nil)

        // Nor by a drop: a plain web view takes one, ours has nothing that would.
        func drops(_ view: UIView) -> Bool { view.interactions.contains { $0 is UIDropInteraction } || view.subviews.contains(where: drops) }
        #expect(drops(plain.view))
        #expect(!drops(shown.view))
    }

    /// While a screen is pushed over the chat, or swiped back, the chat is still in the window
    /// with nothing presented over it, and is not seen.
    @Test func aPageIsNotSeenWhileAScreenIsPushed() async throws {
        let shown = try await Shown()
        defer { shown.done() }
        shown.keeper.seen = nil
        shown.keeper.lineInSight = true
        let chat = UIViewController()
        let stack = UINavigationController(rootViewController: chat)
        shown.window.rootViewController = stack
        chat.view.addSubview(shown.view)
        shown.view.frame = chat.view.bounds
        for _ in 0..<40 where !PageFrame.Keeper.inFront(shown.view) { try await Task.sleep(for: .milliseconds(25)) }
        #expect(shown.keeper.canShowLine())
        stack.pushViewController(UIViewController(), animated: true)
        var samples = 0
        while shown.view.window != nil, stack.transitionCoordinator != nil, samples < 100 {
            #expect(!PageFrame.Keeper.inFront(shown.view))
            #expect(!shown.keeper.canShowLine())
            samples += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(samples > 0)
        // Not on top of its stack, even if still in the window.
        #expect(!PageFrame.Keeper.inFront(shown.view))
        stack.popViewController(animated: false)
        for _ in 0..<40 where !PageFrame.Keeper.inFront(shown.view) { try await Task.sleep(for: .milliseconds(25)) }
        #expect(shown.keeper.canShowLine())
    }

    /// The check a page's line is in sight by: a measurement says which line it was of, and
    /// comes again when the line changes even where it stands where it stood.
    @Test func aLinesPlaceIsMeasuredAgainWhenOnlyTheLineChanges() async throws {
        @MainActor final class Heard { var said: [Int] = [] }
        struct Place: Equatable { let rect: CGRect; let which: Int }
        struct Probe: View {
            let which: Int
            let heard: Heard
            var body: some View {
                Text("Sent").frame(width: 100, height: 20)
                    .onGeometryChange(for: Place.self) { Place(rect: $0.frame(in: .global), which: which) } action: { heard.said.append($0.which) }
            }
        }
        let heard = Heard()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 200, height: 100)
        let host = UIHostingController(rootView: Probe(which: 1, heard: heard))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for _ in 0..<40 where heard.said.last != 1 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(heard.said.last == 1)
        host.rootView = Probe(which: 2, heard: heard)
        for _ in 0..<40 where heard.said.last != 2 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(heard.said.last == 2)
    }
}
