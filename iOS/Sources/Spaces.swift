import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import WebKit

/// Stay inside the current window, including during split view and resizing.
struct SpacesSize: PresentationSizing {
    let width: CGFloat
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        var size = PagePresentationSizing.page.proposedSize(for: root, context: context)
        if width >= 720 {
            size.width = min(1240, width - 56)
            size.height = min(850, size.height ?? 850)
        }
        return size
    }
}

enum SpaceGrid {
    static func columns(width: CGFloat, count: Int, accessible: Bool) -> Int {
        // Account for two 16pt outer margins and 16pt between cards.
        let minimum: CGFloat = accessible ? 408 : 316
        return max(1, min(3, count, Int((width - 16) / (minimum + 16))))
    }
}

/// The wide sidebar opens the same collection in a sheet, leaving its chat in place.
struct SpacesSheet: View {
    let roster: RosterModel
    let open: (Route) -> Void
    @State private var creating = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SpacesFeed(roster: roster, active: !creating, inSheet: true, create: { creating = true }, open: open)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("New Space", systemImage: "plus") { creating = true }
                    }
                }
                .sheet(isPresented: $creating) { NewSpace(roster: roster, open: open) }
        }
    }
}

extension EnvironmentValues {
    @Entry var openSpace: (SpacePanel) -> Void = { _ in }
}

private struct SpaceLaunch: Identifiable, Hashable {
    let panel: SpacePanel
    let action: SpaceAction?
    var id: String { panel.id }
}

enum SpaceAction: Hashable {
    case ask, team, schedule, redesign
    var starter: String {
        switch self {
        case .ask, .team: ""
        case .schedule: "Update this Space every morning. Only let me know if something needs my attention."
        case .redesign: "Redesign this Space to fit the card. Keep the most useful information up front and put the rest in the expanded view."
        }
    }
}

struct SpacesFeed: View {
    let roster: RosterModel
    let active: Bool
    var inSheet = false
    let create: () -> Void
    let open: (Route) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var showingHealth = false
    private var wellness: WellnessCenter? {
        guard let center = roster.deviceConnections?.phone?.health, center.enabled else { return nil }
        return center
    }
    @State private var expanded: SpaceLaunch?
    @State private var width: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var refresh = 0
    @State private var moving: [SpacePanel]?
    @State private var failedMove: SpacePanel?
    @State private var position = ScrollPosition(edge: .top)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func move(_ panel: SpacePanel, to destination: Int, in panels: [SpacePanel]) {
        guard roster.canMoveSpaces, moving == nil, let start = panels.firstIndex(of: panel), start != destination,
              panels.indices.contains(destination), roster.spacePanels == panels else { return }
        var ordered = panels
        ordered.insert(ordered.remove(at: start), at: destination)
        failedMove = nil
        withAnimation(reduceMotion ? nil : .snappy) { moving = ordered }
        let load = roster.loadCount
        Task {
            let saved = await roster.moveSpace(panel, to: destination, in: load)
            moving = nil
            failedMove = !saved && active && load == roster.loadCount ? panel : nil
        }
    }

    private func movement(for panel: SpacePanel, in panels: [SpacePanel], grid: Bool) -> SpaceMove? {
        guard roster.canMoveSpaces, moving == nil, panels.count > 1, let index = panels.firstIndex(of: panel) else { return nil }
        return SpaceMove(index: index, count: panels.count, grid: grid) { move(panel, to: $0, in: panels) }
    }

    private func reorder(_ change: ReorderDifference<String, ReorderableSingleCollectionIdentifier>, in panels: [SpacePanel]) {
        guard change.sources.count == 1, let panel = panels.first(where: { $0.id == change.sources.first }) else { return }
        switch change.destination.position {
        case .end: move(panel, to: panels.count - 1, in: panels)
        case .before(let id):
            guard let index = panels.filter({ $0.id != panel.id }).firstIndex(where: { $0.id == id }) else { return }
            move(panel, to: index, in: panels)
        }
    }

    var body: some View {
        let theme = Theme(scheme)
        let saved = roster.spacePanels
        let panels = moving.flatMap { Set($0) == Set(saved) ? $0 : nil } ?? saved
        let creating = roster.creatingSpaces
        let columns = SpaceGrid.columns(width: width, count: panels.count + creating.count + (wellness == nil ? 0 : 1), accessible: typeSize.isAccessibilitySize)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let failedMove, saved.contains(failedMove) {
                    Text(roster.canMoveSpaces ? "Couldn’t save the new order. Try moving the card again."
                                             : "This gateway couldn’t save the new order.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if wellness == nil && panels.isEmpty && creating.isEmpty && roster.phase == .loading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 160)
                } else if wellness == nil && panels.isEmpty && creating.isEmpty && roster.connectionIssue == nil {
                    VStack(alignment: .leading, spacing: 12) {
                        Image(systemName: "square.stack").font(.title)
                        Text("What would you like to track?").font(.title3.weight(.semibold))
                        Text("Ask a bot to make a Space for your reading list, your week or anything else you check often.")
                            .foregroundStyle(.secondary)
                        Button("New Space", systemImage: "plus", action: create)
                            .buttonStyle(.borderedProminent).tint(theme.unread).padding(.top, 4)
                    }
                    .padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.bubble, in: .rect(cornerRadius: 22))
                }
                if columns == 1 {
                    cards(panels, grid: false)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: columns), spacing: 20) {
                        cards(panels, grid: true)
                    }
                }
            }
            .reorderContainer(for: SpacePanel.self, isEnabled: roster.canMoveSpaces && moving == nil && panels.count > 1) { change in
                reorder(change, in: panels)
            }
            .frame(maxWidth: columns == 1 ? 540 : 1240)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity)
        .ignoresSafeArea(.container, edges: .horizontal)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        #if DEBUG && targetEnvironment(simulator)
        .task(id: saved.first) {
            guard roster.gatewayIsFixed, inSheet, let panel = saved.first,
                  ProcessInfo.processInfo.arguments.contains("-HermieSpaceDetailFixture") else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            expanded = SpaceLaunch(panel: panel, action: nil)
        }
        #endif
        .safeAreaInset(edge: .top, spacing: 0) {
            if inSheet { ConnectionNotice(roster: roster) }
        }
        .scrollPosition($position)
        .onChange(of: active) { if !active { failedMove = nil } }
        .onChange(of: creating.first?.item.id) { _, item in
            if item != nil { position.scrollTo(edge: .top) }
        }
        .refreshable { refresh += 1 }
        .background(theme.canvas)
        .sheet(isPresented: inSheet ? .constant(false) : $showingHealth) {
            if let wellness {
                NavigationStack {
                    WellnessDetail(center: wellness)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { showingHealth = false } }
                        }
                }
            }
        }
        .navigationDestination(isPresented: inSheet ? $showingHealth : .constant(false)) {
            if let wellness { WellnessDetail(center: wellness) }
        }
        .onChange(of: wellness != nil) { if wellness == nil { showingHealth = false } }
        .sheet(item: inSheet ? .constant(nil) : $expanded) { launch in
            detail(launch)
        }
        .navigationDestination(item: inSheet ? $expanded : .constant(nil)) { launch in
            detail(launch)
        }
        .onChange(of: PhoneNotifications.shared.tapped) { if PhoneNotifications.shared.tapped != nil { expanded = nil } }
    }

    @ViewBuilder private func cards(_ panels: [SpacePanel], grid: Bool) -> some View {
        ForEach(roster.creatingSpaces, id: \.item.id) { creation in
            CreatingSpaceCard(roster: roster, bot: creation.bot, chat: creation.chat, item: creation.item) {
                open(.bot(creation.bot.id))
            }
        }
        if let wellness {
            Button { showingHealth = true } label: { WellnessSpace(center: wellness) }
                .buttonStyle(.plain)
                .task(id: active) { if active { wellness.refresh() } }
        }
        ForEach(panels) { panel in
            if let bot = roster.bots.first(where: { $0.id == panel.botID }) {
                SpaceSurface(roster: roster, bot: bot, panel: panel, active: active && expanded == nil,
                             refresh: refresh, open: open, expand: { action in
                    expanded = SpaceLaunch(panel: panel, action: action)
                }, movement: movement(for: panel, in: panels, grid: grid))
                    .id(panel)
            }
        }
        .reorderable()
    }

    private func detail(_ launch: SpaceLaunch) -> some View {
        SpaceDetail(roster: roster, panel: launch.panel, initial: launch.action, pushed: inSheet) { route in
            expanded = nil
            open(route)
        }
    }
}

struct SpaceDetail: View {
    let roster: RosterModel
    let panel: SpacePanel
    var initial: SpaceAction?
    var pushed = false
    let open: (Route) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if pushed {
            content
        } else {
            NavigationStack {
                content.toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                    }
                }
            }
        }
    }

    private var content: some View {
        Group {
            if let bot = roster.bots.first(where: { $0.id == panel.botID }),
               let current = bot.spacePanels.first(where: { $0.path == panel.path }) {
                SpaceSurface(roster: roster, bot: bot, panel: current, active: true, refresh: 0,
                             open: open, expand: nil, initial: initial)
            } else {
                ContentUnavailableView("Space unavailable", systemImage: "square.stack")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SpaceSurface: View {
    let roster: RosterModel
    let bot: Bot
    let panel: SpacePanel
    let active: Bool
    let refresh: Int
    let open: (Route) -> Void
    let expand: ((SpaceAction?) -> Void)?
    var initial: SpaceAction?
    var movement: SpaceMove?
    @Environment(\.spacePreviews) private var previews
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @State private var visible = false
    @State private var version = 0
    @State private var document: SpacePreviews.Document?
    @State private var rendered: SpacePreviews.Preview?
    @State private var renderAfter = ContinuousClock.now - .seconds(60)
    @State private var pageHeight: CGFloat = 160
    @State private var refreshing = false
    @State private var failed = false
    @State private var rendererFailed = false
    @State private var removing = false
    @State private var problem: String?
    @State private var action: SpaceAction?
    @State private var team: TeamRequest?
    @State private var pickingTeam = false
    @State private var drafts: [SpaceAction: String] = [:]
    @FocusState private var focused: Bool

    private var compact: Bool { expand != nil }
    private var onScreen: Bool { active && (!compact || visible) }
    private var viewing: Bool { onScreen && scene == .active }
    private struct Read: Hashable {
        let panel: SpacePanel
        let version: Int
        let refresh: Int
        let recovery: Int
        let load: Int
    }

    var body: some View {
        Group {
            if let expand {
                tile(expand)
            } else {
                detail
            }
        }
        .onChange(of: onScreen) { _, visibleNow in
            if !visibleNow {
                rendered = nil
                document = nil
            }
        }
        .task(id: viewing ? Read(panel: panel, version: version, refresh: refresh, recovery: roster.recoveries, load: roster.loadCount) : nil) {
            guard viewing else {
                refreshing = false
                return
            }
            let load = roster.loadCount
            if document == nil { document = previews?.document(for: key) }
            var periodic = false
            repeat {
                refreshing = true
                do {
                    let html = try await roster.panelSource(panel, in: load)
                    try Task.checkCancellation()
                    if document?.html != html || rendererFailed {
                        let copy = SpacePreviews.Document(key: key, html: html)
                        previews?.remember(copy)
                        document = copy
                        rendererFailed = false
                    } else if compact && periodic {
                        // A local clock or calculation may have changed even with identical HTML.
                        renderAfter = .now
                    }
                    failed = false
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    failed = true
                }
                refreshing = false
                periodic = true
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            } while !Task.isCancelled
        }
        .onChange(of: version) { renderAfter = .now }
        .onChange(of: refresh) { renderAfter = .now }
        .confirmationDialog("Remove this Space? Its file and any routines stay with \(bot.title).",
                            isPresented: $removing, titleVisibility: .visible) {
            Button("Remove from Spaces", role: .destructive) {
                let load = roster.loadCount
                Task {
                    if await roster.keepPanel(panel, adding: false, in: load) {
                        if !compact { dismiss() }
                    } else { problem = "Couldn’t remove this Space. Try again." }
                }
            }
        }
    }

    private var key: SpacePreviews.Key {
        SpacePreviews.Key(roster: ObjectIdentifier(roster), load: roster.loadCount, panel: panel,
                          width: width, scheme: scheme, typeSize: typeSize)
    }

    @ViewBuilder private var page: some View {
        let activeDocument = document ?? previews?.document(for: key)
        let prior = compact ? (rendered?.key == key ? rendered : previews?.preview(for: key)) : nil
        if let prior, prior.documentID == activeDocument?.id, prior.rendered >= renderAfter {
            prior.card
            if rendererFailed { Text("Some parts of this Space are unavailable.").font(.footnote).foregroundStyle(.secondary) }
        } else if let activeDocument, viewing, !compact || width > 0 {
            SpacePage(document: activeDocument, compact: compact, key: key, prior: prior,
                      rendererFailed: $rendererFailed, rendered: $rendered)
                .id(activeDocument.id)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        } else if let prior {
            prior.card
        } else if failed && activeDocument == nil {
            VStack(spacing: 8) {
                Text("Couldn’t load \(panel.title)")
                if compact && roster.connectionIssue == nil { Label("Try Again", systemImage: "arrow.clockwise") }
            }
            .frame(maxWidth: .infinity, minHeight: 160)
        } else {
            ProgressView().frame(maxWidth: .infinity).frame(height: pageHeight)
        }
    }

    private func tile(_ expand: @escaping (SpaceAction?) -> Void) -> some View {
        let theme = Theme(scheme)
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            // A single native gesture target. The expanded view owns all page interaction.
            let retry = failed && document == nil && previews?.preview(for: key) == nil
            Button {
                if retry { version += 1 } else { expand(nil) }
            } label: {
                page.allowsHitTesting(false).accessibilityHidden(true)
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                    .background(theme.bubble)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(theme.bubbleEdge) }
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(panel.title), \(bot.title)")
            .accessibilityHint(retry ? "Try loading this Space again" : "Opens the full Space")
            .contextMenu {
                Button("Ask \(bot.title)", systemImage: "questionmark.bubble") { expand(.ask) }
                if let movement {
                    Menu("Move", systemImage: "arrow.up.arrow.down") { movement.actions }
                }
                options
            }
            .accessibilityActions { movement?.actions }
            HStack(spacing: 5) {
                BotAvatar(roster.look(for: bot), size: 16)
                Text(verbatim: bot.title).lineLimit(1)
                Spacer()
                if !retry && (failed || rendererFailed) && roster.connectionIssue == nil {
                    Button("Try Again") { version += 1 }
                }
            }
            .padding(.horizontal, 6).font(.caption).foregroundStyle(.secondary)
            warning
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
    }

    @ViewBuilder private var warning: some View {
        if failed && roster.connectionIssue == nil && (document != nil || (compact && previews?.preview(for: key) != nil)) {
            Text("Couldn’t refresh. Showing the last copy.").font(.footnote).foregroundStyle(.secondary)
        }
        if let problem { Text(problem).font(.footnote).foregroundStyle(.secondary) }
    }

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                page
            }.frame(maxWidth: .infinity)
        }
        .background(Theme(scheme).canvas)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 7) {
                    BotAvatar(roster.look(for: bot), size: 24)
                    Text(verbatim: panel.title).font(.headline).lineLimit(1)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Space options", systemImage: "ellipsis") { options }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { ConnectionNotice(roster: roster) }
        .safeAreaInset(edge: .bottom) { composer }
        .sheet(isPresented: $pickingTeam) {
            TeamPicker(roster: roster, lead: bot, current: team) { choice in
                team = choice
                action = .ask
                focused = true
            }
        }
        .onAppear { if let initial, action == nil { begin(initial) } }
    }

    @ViewBuilder private var options: some View {
        Button("Refresh", systemImage: "arrow.clockwise") { version += 1 }.disabled(refreshing)
        if !roster.teammates(for: bot).isEmpty {
            Button("Bring in bots…", systemImage: "person.2") { begin(.team) }
        }
        Button("Schedule updates", systemImage: "clock") { begin(.schedule) }
        Button("Redesign this Space", systemImage: "paintbrush") { begin(.redesign) }
        Button("Open chat", systemImage: "bubble.left") { open(.bot(bot.id)) }
        Divider()
        Button("Remove Space", role: .destructive) { removing = true }
    }

    private func begin(_ kind: SpaceAction) {
        if let expand { expand(kind); return }
        if kind == .team { pickingTeam = true; return }
        action = kind
        focused = true
    }

    private var composer: some View {
        let selected = action ?? .ask
        let request: SpaceRequest = switch selected {
        case .ask, .team: .ask(panel.path)
        case .schedule: .schedule(panel.path)
        case .redesign: .redesign(panel.path)
        }
        let text = Binding(get: { drafts[selected] ?? selected.starter }, set: { drafts[selected] = $0 })
        let placeholder = switch selected {
        case .ask, .team: "Ask \(bot.title)…"
        case .schedule: "When should this update?"
        case .redesign: "How should this Space look?"
        }
        return VStack(alignment: .leading, spacing: 6) {
            if failed && roster.connectionIssue == nil {
                HStack {
                    warning
                    Button("Try Again") { version += 1 }.frame(minHeight: 44)
                }
            } else {
                warning
            }
            VStack(spacing: 0) {
                if selected == .ask, let team {
                    RequestLabel(request: .team(team, nil), title: team.label(for: bot, in: roster),
                                 edit: { pickingTeam = true }, remove: { self.team = nil })
                        .padding(.leading, 10)
                } else if selected != .ask {
                    HStack {
                        Text(request.label).font(.subheadline.weight(.medium))
                        Spacer()
                        Button("Cancel", systemImage: "xmark.circle.fill") { action = .ask }
                            .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    }.foregroundStyle(.secondary).padding(.leading, 10)
                }
                HStack(alignment: .bottom, spacing: 6) {
                    TextField(placeholder, text: text, axis: .vertical)
                        .focused($focused).lineLimit(1...5).padding(.vertical, 11).padding(.leading, 10)
                    SendSpace(roster: roster, bot: bot, request: request, words: text.wrappedValue, team: selected == .ask ? team : nil,
                              problem: $problem, open: open)
                }
            }
            .padding(6)
            .glassEffect(.regular, in: .rect(cornerRadius: 28))
        }.frame(maxWidth: 640).padding(.horizontal, 16).padding(.bottom, 8)
    }
}

/// Keep the independent composer intact until this specific request starts.
/// Loading a chat can suspend across account changes, bot deletion or dismissal.
private struct SendSpace: View {
    let roster: RosterModel
    let bot: Bot
    let request: SpaceRequest
    let words: String
    let team: TeamRequest?
    @Binding var problem: String?
    let open: (Route) -> Void
    @State private var preparing = false
    @State private var operation: Task<Void, Never>?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if request == .build {
                Button { send(text) } label: {
                    Text(preparing ? "Opening chat…" : "Create Space").frame(maxWidth: .infinity)
                }.controlSize(.large).buttonStyle(.borderedProminent)
            } else {
                Button { send(text) } label: {
                    Image(systemName: "arrow.up").font(.body.weight(.bold))
                        .foregroundStyle(Theme(scheme).canvas)
                        .frame(width: 34, height: 34).background(Theme(scheme).text, in: Circle())
                        .frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Send to \(bot.title)")
                    .opacity(text.isEmpty || preparing ? 0.5 : 1)
            }
        }
        .disabled(text.isEmpty || preparing)
        .onDisappear { operation?.cancel() }
        .onChange(of: bot.id) { operation?.cancel() }
        .onChange(of: team.map { ChatRequest.team($0, request) } ?? .space(request)) { operation?.cancel() }
        .onChange(of: words) {
            if preparing { operation?.cancel(); problem = "Your request changed. Send it when you’re ready." }
        }
    }

    private func send(_ text: String) {
        guard !preparing, !text.isEmpty else { return }
        let load = roster.loadCount
        let chat = roster.chat(for: bot)
        problem = nil
        preparing = true
        operation = Task { @MainActor in
            defer { preparing = false }
            if chat.phase != .loaded { await chat.load(bot, from: roster) }
            guard !Task.isCancelled else { return }
            guard load == roster.loadCount, let current = roster.bots.first(where: { $0.id == bot.id }),
                  !roster.deleting.contains(bot.id), roster.chat(for: current) === chat else {
                problem = "This chat is unavailable. Try again."
                return
            }
            if chat.unsentSpace != nil {
                problem = "Check the unsent request in \(bot.title)’s chat first."
                return
            }
            if let team, !team.available(for: current, in: roster) {
                problem = "Choose available teammates before sending."
                return
            }
            let message = team.map { ChatRequest.team($0, request).message(text) } ?? request.message(text)
            guard chat.sendSpace(message, creating: request == .build, to: current, through: roster) else {
                problem = chat.isWorking || !chat.questions.open.isEmpty
                    ? "Wait for \(bot.title) to finish or open the chat."
                    : "Couldn’t start this request. Try again."
                return
            }
            open(.bot(bot.id))
        }
    }
}

/// Run a bot's display code with the same WebKit isolation as chat. In this
/// surface there is no send bridge. Only a native action can prepare a message.
private struct SpacePage: View {
    let document: SpacePreviews.Document
    let compact: Bool
    let key: SpacePreviews.Key
    let prior: SpacePreviews.Preview?
    @Binding var rendererFailed: Bool
    @Binding var rendered: SpacePreviews.Preview?
    @State private var admitted = false
    @Environment(\.spacePreviews) private var previews
    @State private var capture = SpaceCapture()
    @State private var ready = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var store: WKWebsiteDataStore?
    @State private var rules: WKContentRuleList?
    @State private var height: CGFloat?
    @State private var issue = false
    @State private var ended = false
    @State private var retry = 0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let cover = !ready && !ended ? prior : nil
        content
            .task(id: compact && !ended ? key.width : nil) {
                guard compact, !ended else { return }
                admitted = false
                // Wait for resizing to settle before requesting a render slot.
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let renders = previews?.renders ?? SpaceRenderQueue()
                await renders.render {
                    admitted = true
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    if !ready { ended = true }
                }
            }
            .frame(height: cover?.height, alignment: .top)
            .clipped()
            .overlay { if let cover { cover.card.background(Theme(scheme).bubble) } }
            .onChange(of: ended || issue, initial: true) { rendererFailed = ended || issue }
    }

    private struct Frame: Equatable {
        let height: CGFloat?
        let width: CGFloat
        let scheme: ColorScheme
        let size: DynamicTypeSize
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let store, let rules, !ended, !compact || admitted {
                let full = height ?? 160
                let budget = typeSize.isAccessibilitySize ? 360 : 280
                let shown = compact ? min(full, CGFloat(budget)) : full
                PageFrame(html: PageKeeping.document(document.html, scheme: scheme, fontSize: 16,
                                                     space: compact ? .card : .detail, cardHeight: budget), rules: rules, store: store, isSpace: true, capture: compact ? capture : nil) { event in
                    switch event {
                    case .height(let value): height = value
                    case .partMissing: issue = true
                    case .ended: ended = true
                    }
                }
                .frame(height: full).frame(height: shown, alignment: .top).clipped().contentShape(Rectangle())
                .overlay { if height == nil && prior == nil { ProgressView() } }
                .task(id: Frame(height: height, width: key.width, scheme: scheme, size: typeSize)) {
                    guard compact, height != nil, key.width > 0 else { return }
                    // Wait for WebKit to paint at the measured height before replacing the cover.
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                    let image = await capture.picture(height: shown)
                    guard !Task.isCancelled else { return }
                    if let image, !issue || prior == nil {
                        let picture = SpacePreviews.Preview(key: key, image: image, height: shown,
                                                            clipped: full > shown, documentID: document.id)
                        if !issue { previews?.save(picture) }
                        rendered = picture
                    } else {
                        ended = true
                    }
                    ready = true
                }
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        if full > shown {
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: 44)
                        }
                    }
                }
            } else if !ended {
                ProgressView().frame(maxWidth: .infinity).frame(height: 160)
            }
            if ended, let prior { prior.card }
            if issue || ended {
                HStack {
                    Text(ended ? "This Space couldn’t open here." : "Some parts of this Space are unavailable.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if ended && !compact { Button("Try Again") { retry += 1 }.frame(minHeight: 44) }
                }
                .padding(.horizontal, 16)
            }
        }
        .task(id: retry) {
            ready = false
            height = nil
            issue = false
            ended = false
            guard PageKeeping.canKeepIn, let store = PageKeeping.closedStore(), let rules = await PageKeeping.rules.value else {
                ended = true
                return
            }
            guard !Task.isCancelled else { return }
            self.store = store
            self.rules = rules
        }
    }
}

struct NewSpace: View {
    let roster: RosterModel
    let open: (Route) -> Void
    @State private var chosen: Bot.ID?
    @State private var team: TeamRequest?
    @State private var pickingTeam = false
    @State private var prompt = ""
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let theme = Theme(scheme)
        let current = chosen ?? roster.mainBot?.id
        let bots = roster.bots.filter { !roster.deleting.contains($0.id) }
        let bot = bots.first { $0.id == current }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Menu {
                        ForEach(bots) { option in
                            Button { if current != option.id { team = nil }; chosen = option.id } label: {
                                if current == option.id { Label(option.title, systemImage: "checkmark") }
                                else { Text(verbatim: option.title) }
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if let bot { BotAvatar(roster.look(for: bot), size: 32) }
                            Text(bot?.title ?? "Choose a bot").font(.headline)
                            Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                        }
                    }.tint(theme.text)
                    if let bot, team != nil || !roster.teammates(for: bot).isEmpty {
                        HStack(spacing: 6) {
                            Button { pickingTeam = true } label: {
                                Label(team?.label(for: bot, in: roster) ?? "Bring in bots", systemImage: "person.2")
                                    .lineLimit(1).frame(minHeight: 44)
                            }
                            if team != nil {
                                Button { team = nil } label: {
                                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                                }.accessibilityLabel("Remove teammates")
                            }
                        }
                        .font(.subheadline.weight(.medium)).buttonStyle(.plain).foregroundStyle(.secondary)
                        .padding(.vertical, -12)
                        .sheet(isPresented: $pickingTeam) {
                            TeamPicker(roster: roster, lead: bot, current: team) { team = $0 }
                        }
                    }
                    TextField("What should this bot keep track of?", text: $prompt, axis: .vertical)
                        .lineLimit(3...8).padding(16)
                        .background(theme.bubble, in: .rect(cornerRadius: 18))
                    let starters = bot?.starter.map { first in [first] + BotStarter.allCases.filter { $0 != first } } ?? BotStarter.allCases
                    if prompt.isEmpty || starters.contains(where: { $0.space.text == prompt }) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(starters) { starter in
                                Button { prompt = starter.space.text } label: {
                                    HStack {
                                        Label(starter.space.title, systemImage: starter.symbol)
                                        Spacer()
                                        if prompt == starter.space.text { Image(systemName: "checkmark").foregroundStyle(theme.unread) }
                                    }.frame(minHeight: 44).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    if let bot {
                        if let problem { Text(problem).font(.subheadline).foregroundStyle(.secondary) }
                        SendSpace(roster: roster, bot: bot, request: .build, words: prompt, team: team,
                                  problem: $problem, open: open)
                            .tint(theme.unread)
                    }
                }.padding(20)
            }
            .background(theme.canvas)
            .navigationTitle("New Space").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.tint(theme.text) } }
        }
    }
}

struct KeepInSpaces: View {
    let roster: RosterModel
    let bot: Bot
    let path: String
    @Environment(\.openSpace) private var openSpace
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        if let current = roster.bots.first(where: { $0.id == bot.id }), !roster.deleting.contains(bot.id),
           let candidate = SpacePanel(botID: bot.id, path: path, title: SpacePanel.suggestedTitle(path: path)) {
            let chat = roster.chat(for: current)
            VStack(alignment: .leading, spacing: 6) {
                if let kept = current.spacePanels.first(where: { $0.path == path }) {
                    let justAdded = chat.addedSpace == kept
                    HStack(spacing: 10) {
                        Label(justAdded ? "Added to Spaces" : "In Spaces", systemImage: "checkmark")
                            .foregroundStyle(.secondary)
                        Button { openSpace(kept) } label: { Text("Open").fontWeight(.semibold).frame(minWidth: 44, minHeight: 44) }
                        if justAdded {
                            Button { save(kept, adding: false, chat: chat) } label: {
                                Text("Undo").frame(minWidth: 44, minHeight: 44)
                            }
                        }
                    }
                    .font(.subheadline).buttonStyle(.borderless).disabled(saving)
                } else {
                    Button("Add to Spaces", systemImage: "square.stack") { save(candidate, adding: true, chat: chat) }
                        .font(.subheadline.weight(.semibold)).buttonStyle(.bordered)
                        .buttonBorderShape(.capsule).tint(.primary).disabled(saving)
                }
                if failed { Text("Couldn’t update Spaces. Try again.").font(.footnote) }
            }
        }
    }

    private func save(_ panel: SpacePanel, adding: Bool, chat: ChatModel) {
        let load = roster.loadCount
        saving = true
        Task {
            if adding {
                failed = await roster.keepNewSpace(at: panel.path, for: bot, in: load) == nil
                if !failed { chat.keptPreview(at: panel.path) }
            } else {
                failed = !(await roster.keepPanel(panel, adding: false, in: load))
                if !failed && chat.addedSpace == panel { chat.clearAddedSpace() }
            }
            saving = false
        }
    }
}

struct SpaceRecovery: View {
    let roster: RosterModel
    let bot: Bot
    let chat: ChatModel
    @State private var failed = false
    @State private var retrying = false

    var body: some View {
        if let item = chat.unsentSpace {
            VStack(alignment: .leading, spacing: 8) {
                Text(ChatRequest.split(item.message)?.body ?? item.message).lineLimit(4)
                Text(item.reason ?? (item.unconfirmed ? "Check the chat before sending again." : "Request not sent."))
                    .foregroundStyle(.secondary)
                HStack(spacing: 20) {
                    Button(item.unconfirmed ? "Send again" : "Try again") {
                        retrying = true
                        Task {
                            failed = !(await chat.retrySpace(item, to: bot, through: roster))
                            retrying = false
                        }
                    }.disabled(chat.isWorking || retrying)
                    Button("Dismiss") { chat.clearUnsentSpace() }
                }
                if failed { Text("Couldn’t start this request. Try again.").foregroundStyle(.secondary) }
            }
            .font(.subheadline).padding(14)
            .background(.quinary, in: .rect(cornerRadius: 18))
        }
    }
}
