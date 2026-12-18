#if DEBUG && targetEnvironment(simulator)
import HermesBotCore
import HermesBotUI
import HermesKit
import OSLog
import SwiftUI
import UIKit

private let watchLog = Logger(subsystem: "Hermie.Sample", category: "Browser")

/// Synthetic account and page only. A message or remote gateway cannot enable the viewer.
struct WatchFixture {
    let url: URL
    var duffel = false
    var flightAgent = false
    var gateway: (@MainActor ([String: JSONValue]) async throws -> JSONValue)?
    static let scope = ["profile": "trips", "session": "chat-lake", "task": "morning"]

    /// Activity only locates a card. The session RPC supplies its contents and authority.
    static func flightAnchor(in items: [TranscriptItem]) -> String? {
        var review = false
        var previous: String?
        for item in items {
            if case .activity(_, let tools) = item, tools.contains("review_flight") { review = true }
            if case .user = item { review = false }
            if case .date = item { continue }
            if review { previous = item.id }
        }
        return previous
    }

    @MainActor init?(roster: RosterModel, target: ChatTarget) {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "HermieJourneyFixture"), defaults.bool(forKey: "HermieSetupFixture"),
           defaults.bool(forKey: "HermieLoopbackGateway"), target.bot?.name == "default",
           let address = roster.gatewayAddress, address.hasPrefix("127.0.0.1:"),
           let endpoint = URL(string: "http://" + address), endpoint.host == "127.0.0.1" {
            self.init(endpoint: endpoint, roster: roster, target: target)
            flightAgent = defaults.bool(forKey: "HermieFlightAgentFixture")
            duffel = flightAgent || defaults.bool(forKey: "HermieDuffelFixture")
            return
        }
        self.init(enabled: defaults.bool(forKey: "HermieWatchFixture"), port: defaults.integer(forKey: "pretendPort"),
                  fixed: roster.gatewayIsFixed, address: roster.gatewayAddress,
                  profile: target.bot?.id, session: target.bot?.chat?.liveID)
    }

    @MainActor private init(endpoint: URL, roster: RosterModel, target: ChatTarget) {
        url = endpoint
        let load = roster.loadCount
        gateway = { fields in try await roster.browserExperiment(in: target, load: load, fields: fields) }
    }

    init?(enabled: Bool, port: Int, fixed: Bool, address: String?, profile: String?, session: String?) {
        guard enabled, fixed, (1024...65535).contains(port), address == "127.0.0.1:\(port)",
              profile == Self.scope["profile"], session == Self.scope["session"],
              let endpoint = URL(string: "http://127.0.0.1:\(port)/fixture") else { return nil }
        url = endpoint
    }

    struct Read: Encodable {
        let scope = WatchFixture.scope
        let viewer: UUID
        let order: Int
        let watch: Bool
        let last: String?
    }

    struct Update: Decodable {
        var task: String?
        var quote: SampleFare?
        var receipt: String?
        let state: Stage
        let frame: String?
        let jpeg: Data?
        let time: Double?

        func matches(_ current: String?, duffel: Bool = false) -> Bool {
            if duffel {
                guard [.available, .finding, .booking, .review, .confirmed, .stopped, .expired, .unavailable, .uncertain].contains(state),
                      frame == nil, jpeg == nil else { return false }
            } else if state == .finding || state == .booking { return false }
            if state == .unavailable { return true }
            if state == .available { return current == nil && task == nil }
            guard let task, !task.isEmpty, current == nil || task == current else { return false }
            if state == .review || state == .confirmed || state == .booking {
                guard let quote, quote.valid, quote.isDuffel == duffel else { return false }
                if state == .confirmed { return receipt?.isEmpty == false }
            }
            return true
        }
    }

    enum Stage: String, Decodable {
        case search, flights, fares, bags, summary, done, stopped, loading, `private`, offline, busy
        case available, finding, booking, entry, verified, review, confirmed, expired, unavailable, uncertain
        var finished: Bool { [.done, .stopped, .confirmed, .expired, .unavailable, .uncertain].contains(self) }
        var decision: Bool { [.available, .finding, .booking, .entry, .review, .confirmed].contains(self) }
        var watchable: Bool { [.search, .flights, .fares, .bags, .summary].contains(self) }
        var title: String {
            switch self {
            case .available: "Try a sample booking"
            case .finding: "Finding a nonstop flight…"
            case .booking: "Confirming booking…"
            case .entry: "Verify your account"
            case .verified: "Preparing your fare…"
            case .review: "Review flight"
            case .confirmed: "Sample booking confirmed"
            case .expired: "This fare has changed or expired. No booking was made."
            case .uncertain: "Booking status unknown. Check with the airline before trying again."
            case .unavailable: "Sample unavailable in this chat"
            case .search: "Filtering for nonstop flights"
            case .flights: "Checking arrival times"
            case .fares: "Comparing fares"
            case .bags: "Adding carry-on fees"
            case .summary: "Checking the final price"
            case .done: "Northstar’s 5:10 AM nonstop lands at 11:04 AM. Standard is $228 with a carry-on, $15 less than Basic with the bag added."
            case .stopped: "Flight search stopped"
            case .loading: "Checking the page…"
            case .private: "Private step in progress"
            case .offline: "Reconnecting…"
            case .busy: "Watching on another device"
            }
        }
    }

    private final class LocalOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard UserDefaults.standard.bool(forKey: "HermieWatchMetrics") else { return }
            for m in metrics.transactionMetrics {
                let bytes = m.countOfRequestHeaderBytesSent + m.countOfRequestBodyBytesSent
                    + m.countOfResponseHeaderBytesReceived + m.countOfResponseBodyBytesReceived
                watchLog.notice("Watch HTTP bytes \(bytes, privacy: .public)")
            }
        }
    }

    private static let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()

    @MainActor func journey(_ action: String, viewer: UUID, task: String?, reviewed: SampleFare? = nil,
                            read: Read? = nil) async throws -> Update {
        guard let gateway else { throw CancellationError() }
        var fields: [String: JSONValue] = ["action": .string(action), "viewer": .string(viewer.uuidString)]
        if duffel { fields["provider"] = .string(flightAgent ? "duffel-agent" : "duffel-test") }
        if let task { fields["task"] = .string(task) }
        if flightAgent && (action == "approve" || action == "stop") {
            guard let revision = reviewed?.revision else { throw CancellationError() }
            fields["revision"] = .number(Double(revision))
        }
        if action == "approve" {
            guard let reviewed, reviewed.isDuffel == duffel, let task else { throw CancellationError() }
            fields["session_id"] = .string(reviewed.session)
            fields["offer"] = .string(reviewed.offer)
            let data = try reviewed.approvalData(task: task, viewer: viewer)
            fields["signature"] = .string(try SampleOwner.key.signature(for: data).base64EncodedString())
        }
        if let read {
            fields["order"] = .number(Double(read.order))
            fields["watch"] = .bool(read.watch)
            if let last = read.last { fields["last"] = .string(last) }
        }
        let result: JSONValue
        do { result = try await gateway(fields) }
        catch GatewayError.unsupported, GatewayError.rejected, GatewayError.unauthorized {
            return Update(state: .unavailable, frame: nil, jpeg: nil, time: nil)
        }
        let update = try JSONDecoder().decode(Update.self, from: JSONEncoder().encode(result))
        guard update.matches(task, duffel: duffel),
              !flightAgent || update.quote == nil || update.quote?.revision != nil,
              reviewed == nil || update.quote == nil || reviewed == update.quote ||
                (flightAgent && (update.quote?.revision ?? 0) > (reviewed?.revision ?? 0)) else {
            return Update(state: .unavailable, frame: nil, jpeg: nil, time: nil)
        }
        return update
    }

    @MainActor func read(_ read: Read, task: String?) async throws -> Update {
        if gateway != nil { return try await journey("read", viewer: read.viewer, task: task, read: read) }
        return try await post("watch", body: JSONEncoder().encode(read))
    }

    func stop() async throws -> Update {
        try await post("stop", body: JSONEncoder().encode(["scope": Self.scope]))
    }

    private func post(_ path: String, body: Data) async throws -> Update {
        var request = URLRequest(url: url.appending(path: path), timeoutInterval: 1.5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        request.httpBody = body
        let (data, response) = try await Self.client.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode
        if code == 409 { return Update(state: .busy, frame: nil, jpeg: nil, time: nil) }
        guard code == 200, data.count <= 1_000_000 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Update.self, from: data)
    }
}

struct WatchFrame {
    private(set) var image: UIImage?
    private(set) var id: String?
    private(set) var captured: Double?

    mutating func accept(_ update: WatchFixture.Update, watching: Bool) {
        guard watching, update.state.watchable, let frame = update.frame else { self = Self(); return }
        guard frame != id else { return }
        guard let jpeg = update.jpeg, let value = UIImage(data: jpeg), value.size == CGSize(width: 1000, height: 800) else { self = Self(); return }
        image = value
        id = frame
        captured = update.time
    }
}

/// Keep a pending fare at its visible anchor. The final outcome belongs to
/// the turn that selected the approved or declined revision, even without a quote.
struct FlightPlacement: Equatable {
    private(set) var position: ActionPlacement?
    private(set) var selectedAt: String?
    var anchor: String? { position?.anchor }
    var updatedAbove: Bool { anchor != selectedAt }

    mutating func receive(_ stage: WatchFixture.Stage, revision: Int?, origin: String,
                          fits: Bool, stillPresent: Bool) {
        if stage == .review, let revision {
            if position?.revision != String(revision) || !stillPresent { selectedAt = origin }
            position = ActionPlacement(revision: String(revision), origin: origin, previous: position,
                                       visible: fits, stillPresent: stillPresent)
        } else if stage.finished || stage == .booking {
            let end = stillPresent ? selectedAt ?? origin : origin
            selectedAt = end
            position = ActionPlacement(revision: "settled", origin: end, previous: nil, visible: false, stillPresent: false)
        }
    }
}

struct BrowserSample: View {
    let fixture: WatchFixture
    let theme: Theme
    var working = false
    var updatedAbove = false
    var placeFlight: ((WatchFixture.Stage, Int?, Bool) -> Void)?
    @Environment(\.chatClear) private var clear
    @ScaledMetric(relativeTo: .footnote) private var cueHeight: CGFloat = 36
    @State private var checked = false
    @State private var cardVisible = false
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // This experiment admits one viewer per run and stores no claim on disk.
    private static let localViewer = UUID()
    private var viewer: UUID { Self.localViewer }
    @State private var task: String?
    @State private var fare: SampleFare?
    @State private var receipt: String?
    @State private var submitted = false
    @State private var order = 0
    @State private var stage = WatchFixture.Stage.loading
    @State private var frame = WatchFrame()
    @State private var inline = false
    @State private var expanded = false
    @State private var stopping = false
    @State private var visible = true

    private var watching: Bool { scene == .active && (expanded || (visible && inline)) && !stage.finished }
    private var live: Bool { watching && frame.image != nil }

    var body: some View {
        Group {
            if fixture.flightAgent && (stage == .available || stage == .loading || (task == nil && stage == .offline)) {
                // A normal conversation stays empty of checkout controls until a real offer is ready.
                Color.clear.frame(height: 0).accessibilityHidden(true)
            } else if fixture.duffel && (stage == .loading || stage == .offline) {
                ProgressView().frame(maxWidth: .infinity).padding()
            } else if stage.decision {
                if !expanded {
                    decision.onGeometryChange(for: Bool.self) { [clear, cueHeight] proxy in
                        // A price alone is insufficient. Reserve space for the
                        // update cue and keep both header and controls in view.
                        let rect = proxy.frame(in: .named(InlinePage.pane))
                        return clear.map { rect.minY >= $0.lowerBound + cueHeight && rect.maxY <= $0.upperBound } ?? false
                    } action: { cardVisible = $0 }
                }
            } else if stage == .stopped {
                Label(fixture.duffel ? "No booking made · No charge" : stage.title,
                      systemImage: fixture.duffel ? "xmark.circle" : "stop.circle")
                    .font(.subheadline).foregroundStyle(theme.secondaryText)
            } else if stage.finished {
                Text(stage.title).foregroundStyle(theme.text).padding(14)
                    .background(theme.bubble, in: RoundedRectangle(cornerRadius: 20))
            } else if inline {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        heading
                        Spacer(minLength: 0)
                        control("Expand viewer", "arrow.up.left.and.arrow.down.right") { expanded = true }
                        control("Minimize viewer", "chevron.up") { minimize() }
                    }
                    .padding(.leading, 8).padding(.vertical, 5)
                    Button { expanded = true } label: { viewport(large: false) }
                        .buttonStyle(.plain).accessibilityLabel("Open full screen")
                    HStack {
                        if stage != .private && stage != .busy { status }
                        Spacer()
                        stop
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                }
                .padding(.horizontal, 8)
                .background(theme.bubble, in: RoundedRectangle(cornerRadius: 21))
                .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(theme.bubbleEdge, lineWidth: 1) }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { inline = true }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "globe").foregroundStyle(theme.secondaryText)
                            Text("Chicago flights").font(.subheadline.weight(.medium))
                            Text("Watch").font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(theme.raised, in: Capsule())
                        }
                        .padding(.leading, 14).padding(.trailing, 7).padding(.vertical, 6)
                        .frame(minHeight: 46).background(theme.bubble, in: RoundedRectangle(cornerRadius: 24))
                    }
                    .buttonStyle(.plain).accessibilityLabel("Watch Chicago flights")
                    status.padding(.leading, 14)
                }
            }
        }
        .foregroundStyle(theme.text)
        .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }
        .accessibilityHidden(expanded)
        .fullScreenCover(isPresented: $expanded) { fullScreen }
        .onChange(of: watching) { if !watching { frame = WatchFrame() } }
        .task(id: [scene == .active, watching, stopping, submitted, fixture.flightAgent && working]) { await poll() }
    }

    private var decision: some View {
        let displayed = fare
        let busy = submitted || (fixture.flightAgent && (working || !checked))
        return JourneyDecision(stage: stage, duffel: fixture.duffel, fare: displayed, receipt: receipt, busy: busy, theme: theme, updated: updatedAbove) { action in
            guard !busy, !submitted, scene == .active, displayed == fare else { return }
            submitted = true
            let reviewed = action == "approve" || fixture.flightAgent ? displayed : nil
            Task {
                defer { submitted = false }
                do {
                    let update = try await fixture.journey(action, viewer: viewer, task: task, reviewed: reviewed)
                    apply(update)
                } catch {
                    // Recover the status only. A lost confirmation must never replay a purchase.
                    frame = WatchFrame()
                    stage = .offline
                }
            }
        }
    }

    private func apply(_ update: WatchFixture.Update) {
        if fixture.duffel, let fare, let incoming = update.quote, incoming != fare {
            guard fixture.flightAgent, let old = fare.revision, let new = incoming.revision,
                  old != new else { stage = .uncertain; return }
            guard new > old, !stage.finished, stage != .booking else { return }
        }
        if fixture.flightAgent { placeFlight?(update.state, update.quote?.revision, cardVisible) }
        checked = true
        if let id = update.task { task = id }
        stage = update.state
        if update.state != .uncertain { fare = update.quote }
        receipt = update.receipt
        frame.accept(update, watching: watching)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if live { Circle().fill(.green).frame(width: 7, height: 7).accessibilityLabel("Live") }
                Text("Chicago flights").font(.subheadline.weight(.semibold))
            }
            Text(stage.decision ? stage.title : "Northstar · Sample").font(.caption).foregroundStyle(theme.secondaryText)
        }
    }

    private var status: some View {
        Text(stage.title).font(.footnote).foregroundStyle(theme.secondaryText)
    }

    private func control(_ label: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.footnote.weight(.semibold))
                .frame(width: 32, height: 32).background(theme.raised, in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }

    private var stop: some View {
        Button {
            stopping = true
            Task {
                defer { stopping = false }
                do {
                    if fixture.gateway != nil {
                        apply(try await fixture.journey("stop", viewer: viewer, task: task))
                    } else {
                        apply(try await fixture.stop())
                    }
                } catch { stage = .offline; frame = WatchFrame() }
            }
        } label: {
            Label(stopping ? "Stopping…" : "Stop", systemImage: "stop.fill")
                .font(.footnote.weight(.medium)).fixedSize()
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(expanded ? theme.bubble : theme.raised, in: Capsule())
                .overlay { if expanded { Capsule().strokeBorder(theme.bubbleEdge) } }
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(stopping || stage == .offline || stage == .busy)
        .accessibilityLabel("Stop flight search")
    }

    private func minimize() {
        expanded = false
        frame = WatchFrame()
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { inline = false }
    }

    @ViewBuilder private func viewport(large: Bool) -> some View {
        if live, let image = frame.image {
            Group {
                if large { ZoomPage(image: image) }
                else { Image(uiImage: image).resizable().aspectRatio(contentMode: .fit) }
            }
            .frame(maxWidth: .infinity, maxHeight: large ? .infinity : nil)
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .onChange(of: frame.id, initial: true) {
                if large == expanded, let captured = frame.captured, UserDefaults.standard.bool(forKey: "HermieWatchMetrics") {
                    let delay = Int((Date.now.timeIntervalSince1970 - captured) * 1000)
                    watchLog.notice("Watch frame to view ms \(delay, privacy: .public)")
                }
            }
        } else {
            RoundedRectangle(cornerRadius: 13)
                .fill(large ? theme.bubble : theme.raised)
                .aspectRatio(1.25, contentMode: .fit)
                .overlay {
                    VStack(spacing: 8) {
                        if stage == .private {
                            Image(systemName: "lock.fill").font(.title2)
                            Text("Preview hidden during private entry")
                            Text("Resumes automatically").font(.footnote).foregroundStyle(theme.secondaryText)
                        } else if stage == .offline || stage == .busy {
                            Image(systemName: stage == .busy ? "eye.slash" : "wifi.slash").font(.title2)
                            Text(stage == .busy ? stage.title : "Preview disconnected")
                        } else {
                            ProgressView()
                            Text("Opening preview…")
                        }
                    }
                    .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                    .padding().minimumScaleFactor(0.75)
                }
                .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(theme.bubbleEdge) }
        }
    }

    private var fullScreen: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                heading
                Spacer(minLength: 0)
                if !stage.finished || stage.decision {
                    Button { expanded = false } label: {
                        Label("Inline", systemImage: "arrow.down.right.and.arrow.up.left")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.glass).controlSize(.large).accessibilityLabel("Back to inline viewer")
                }
                if !stage.finished && !stage.decision {
                    Button { minimize() } label: {
                        Image(systemName: "chevron.down").font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.glass).controlSize(.large).buttonBorderShape(.circle).accessibilityLabel("Minimize viewer")
                }
            }
            Spacer(minLength: 0)
            if stage.decision {
                ScrollView { decision }.scrollBounceBehavior(.basedOnSize).defaultScrollAnchor(.center)
            } else if stage.finished {
                Text(stage.title).font(.title3).padding()
                Button("Back to chat") { expanded = false }.buttonStyle(.glass)
            } else {
                viewport(large: true).layoutPriority(1)
            }
            Spacer(minLength: 0)
            if !stage.finished && !stage.decision {
                HStack {
                    if stage != .private && stage != .busy { status }
                    Spacer()
                    stop
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: 920).foregroundStyle(theme.text)
        .presentationBackground(theme.canvas)
    }

    private func poll() async {
        checked = false
        guard scene == .active, !stopping, !submitted, !(fixture.flightAgent && working) else { return }
        // A missing seller reply may resolve after the first lookup. Check only
        // status, bounded per foreground visit. Never replay the signed request.
        var remainingChecks = 3
        while !Task.isCancelled {
            if stage == .uncertain, fixture.gateway != nil, remainingChecks > 0 {
                remainingChecks -= 1
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            } else if stage.finished { return }
            order = Int(DispatchTime.now().uptimeNanoseconds / 1000)
            let read = WatchFixture.Read(viewer: viewer, order: order, watch: watching, last: frame.id)
            do {
                let update = try await fixture.read(read, task: task)
                guard !Task.isCancelled, read.order == order, read.watch == watching, !stopping else { return }
                apply(update)
                // Read again when the agent finishes a turn or the conversation reopens.
                if fixture.flightAgent && stage == .available { return }
            } catch {
                guard !Task.isCancelled else { return }
                if submitted { return }
                if stage == .uncertain { continue }
                frame = WatchFrame()
                stage = .offline
            }
            let delay = stage == .booking || stage == .finding ? 450 : (stage.decision ? 3000 : (watching && stage.watchable ? 150 : 850))
            try? await Task.sleep(for: .milliseconds(delay))
        }
    }
}

/// Zoom and pan locally. No gesture or input gets sent to the browser.
private final class ZoomPageView: UIScrollView, UIScrollViewDelegate {
    let page = UIImageView()
    private let crop = CAShapeLayer()
    private let outline = CAShapeLayer()
    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        maximumZoomScale = 3
        page.contentMode = .scaleAspectFit
        addSubview(page)
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggle))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
        layer.mask = crop
        outline.strokeColor = UIColor.black.withAlphaComponent(0.14).cgColor
        outline.fillColor = nil
        outline.lineWidth = 1.2
        layer.addSublayer(outline)
    }
    required init?(coder: NSCoder) { fatalError() }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { page }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = min(bounds.width, bounds.height * 1.25)
        let size = CGSize(width: width, height: width / 1.25)
        if size != page.bounds.size {
            setZoomScale(1, animated: false)
            page.frame = CGRect(origin: .zero, size: size)
            contentSize = size
        }
        page.center = CGPoint(x: max(contentSize.width, bounds.width) / 2, y: max(contentSize.height, bounds.height) / 2)
        // Keep all four corners on the viewport even when part of the page is offscreen.
        let path = UIBezierPath(roundedRect: bounds.intersection(page.frame), cornerRadius: 13).cgPath
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        crop.path = path
        outline.path = path
        CATransaction.commit()
    }
    @objc private func toggle(_ sender: UITapGestureRecognizer) {
        if zoomScale > 1 { setZoomScale(1, animated: true); return }
        let point = sender.location(in: page)
        zoom(to: CGRect(x: point.x - bounds.width / 4, y: point.y - bounds.height / 4,
                        width: bounds.width / 2, height: bounds.height / 2), animated: true)
    }
}

private struct ZoomPage: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context: Context) -> ZoomPageView { ZoomPageView() }
    func updateUIView(_ view: ZoomPageView, context: Context) { view.page.image = image }
}
#endif
