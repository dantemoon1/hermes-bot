import AppKit
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

@main
struct HermesBotApp: App {
    @State private var roster = RosterModel(alerts: .live(), synced: .forApp())
    @State private var panel: Panel?
    @State private var showsDetails = false
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    /// The Bots roster as a rail of faces (⌘B), kept on this Mac.
    @AppStorage("compactSidebar") private var isBotsCompact = false
    /// The Chats sidebar hidden (⌘B), kept on this Mac separately from Bots.
    @AppStorage("hideChatsSidebar") private var isChatsSidebarHidden = false
    @AppStorage(TextZoom.key) private var zoom = 1.0
    @AppStorage(AppIconChoice.key) private var appIcon = AppIconChoice.automatic
    private let updates = Updates.shared
    @Environment(\.openWindow) private var openWindow

    init() {
        // `--write-icon <folder>` draws the app's icon and leaves, for the script that
        // makes the app bundle. No window is opened.
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--write-icon"), arguments.indices.contains(flag + 1) {
            exit(AppIconWriter.write(to: URL(fileURLWithPath: arguments[flag + 1])) ? 0 : 1)
        }
        // `--write-layered-icon <folder>.icon` writes the Mac's layered icon, light, dark and
        // tinted, as an Icon Composer document for `actool`.
        if let flag = arguments.firstIndex(of: "--write-layered-icon"), arguments.indices.contains(flag + 1) {
            exit(AppIconWriter.writeLayered(to: URL(fileURLWithPath: arguments[flag + 1])) ? 0 : 1)
        }
        // `--write-ios-icons <Assets.xcassets>` draws the iPhone app's icons, light, dark and
        // tinted, each Hermie on a square iOS rounds itself, into its app icon and the
        // alternate icons a person may choose.
        if let flag = arguments.firstIndex(of: "--write-ios-icons"), arguments.indices.contains(flag + 1) {
            exit(AppIconWriter.writePhone(catalog: URL(fileURLWithPath: arguments[flag + 1])) ? 0 : 1)
        }
        // `--write-faces <folder>` draws each thing a working face does, frame by frame.
        if let flag = arguments.firstIndex(of: "--write-faces"), arguments.indices.contains(flag + 1) {
            exit(FaceWriter.write(to: URL(fileURLWithPath: arguments[flag + 1])) ? 0 : 1)
        }
        // `--check-sync` says whether this copy may use iCloud Keychain, for the script that
        // makes the app bundle. It reads only whether anything of ours is there.
        if arguments.contains("--check-sync") {
            let works = SyncedKeychain.forApp() != nil
            print(works ? "iCloud Keychain: on" : "iCloud Keychain: off")
            exit(works ? 0 : 1)
        }
        // Single-window app: prevent macOS from adding a conflicting "Show Next Tab (⌃⇥)" menu item.
        NSWindow.allowsAutomaticWindowTabbing = false
        // Needed while the app runs unbundled from `swift run`.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
        DockIcon.show(DockIcon.chosen)
        LitDelete.start()
        ChatModel.personSent = { StarPrompt.shared.messageSent() }
    }

    var body: some Scene {
        // One window: the roster and its connection belong to it.
        Window("Hermie", id: "main") {
            Group {
                if CommandLine.arguments.contains("--avatars") {
                    AvatarGallery()
                } else if CommandLine.arguments.contains("--faces") {
                    FaceGallery()
                } else {
                    MainWindow(
                        roster: roster,
                        panel: $panel,
                        showsDetails: $showsDetails,
                        isBotsCompact: $isBotsCompact,
                        isChatsSidebarHidden: $isChatsSidebarHidden
                    )
                        .modifier(MacHelper(roster: roster))
                        .task {
                            // For screenshots in development: HERMES_BOT_SHOW=details opens the
                            // details pane once things have loaded (=faces with its faces to pick),
                            // =newgroup the New Group sheet, =rail the bots' rail for this run only,
                            // =settings Settings, and =provider the provider step from Settings.
                            guard let wanted = ProcessInfo.processInfo.environment["HERMES_BOT_SHOW"] else { return }
                            try? await Task.sleep(for: .seconds(3))
                            if wanted == "details" || wanted == "faces" { showsDetails = true }
                            if wanted == "rail" {
                                let was = isBotsCompact
                                isBotsCompact = true
                                // Put back as it was once the screenshot has had time.
                                try? await Task.sleep(for: .seconds(4))
                                isBotsCompact = was
                            }
                            if wanted == "newgroup" { panel = .newGroup }
                            if wanted == "settings" { panel = .settings() }
                            if wanted == "provider" { roster.addProvider() }
                        }
                        .task {
                            TelemetryModel.shared.configure(
                                platform: .macos,
                                syncedPreference: SyncedKeychain.forPreferences()
                            )
                            // A bot's name in a message leads to its chat.
                            FlowingText.opens = { link in
                                guard let id = Mentions.bot(of: link) else { return false }
                                if roster.bots.contains(where: { $0.id == id }), panel == nil { roster.selectedID = id }
                                return true
                            }
                            roster.reopenMainWindow = {
                                if !roster.isMakingBot { panel = nil }
                                if !NSApp.windows.contains(where: { $0.canBecomeMain && $0.isVisible }) {
                                    openWindow(id: "main")
                                }
                            }
                            // A window opened again (from the Dock or a notification) finds the
                            // roster already loaded and watched: reading it again would start a
                            // new load and drop what the watch hears meanwhile.
                            if roster.phase != .loaded { await roster.load() }
                        }
                }
            }
            // The Dock's icon follows a choice made in Settings at once.
            .onChange(of: appIcon) { DockIcon.show(appIcon) }
            // For screenshots in both appearances without changing the system setting.
            .preferredColorScheme(
                CommandLine.arguments.contains("--light") ? .light
                    : CommandLine.arguments.contains("--dark") ? .dark : appearance.scheme
            )
        }
        .commands {
            CommandGroup(after: .appInfo) {
                // Only in a copy of the app that can install updates; see Updates.
                if updates.isOn {
                    Button("Check for Updates…") { updates.check() }
                        .disabled(!updates.canCheck)
                }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { panel = .settings() }
                    .keyboardShortcut(",")
                    .disabled(roster.setupCoversWindow || roster.isMakingBot)
            }
            CommandGroup(after: .textEditing) {
                // Again to close it, as in the reference.
                Button("Search…") { panel = panel == .search ? nil : .search }
                    .keyboardShortcut("k")
                    .disabled(roster.setupCoversWindow || roster.isMakingBot)
                Button("Find in Chat") {
                    if let group = roster.showingGroup { roster.room(for: group).find() }
                    else if let target = roster.currentTarget { roster.chat(for: target).find() }
                }
                    .keyboardShortcut("f")
                    .disabled(!hasChat)
            }
            CommandGroup(replacing: .newItem) {
                if roster.appMode == .chats {
                    Button("New Chat") { roster.startNewRegularChat() }
                        .keyboardShortcut("n")
                        .disabled(roster.phase != .loaded || roster.setupCoversWindow || roster.regularChatsPhase == .unsupported || roster.isMakingBot)
                    Button("New Bot") { panel = .newBot }
                        .keyboardShortcut("n", modifiers: [.command, .shift])
                        .disabled(roster.phase != .loaded || roster.setupCoversWindow || roster.cannotMakeBots || roster.isMakingBot)
                } else {
                    Button("New Bot") { panel = .newBot }
                        .keyboardShortcut("n")
                        .disabled(roster.phase != .loaded || roster.setupCoversWindow || roster.cannotMakeBots || roster.isMakingBot)
                    Button("New Chat") { roster.startNewRegularChat() }
                        .keyboardShortcut("n", modifiers: [.command, .shift])
                        .disabled(roster.phase != .loaded || roster.setupCoversWindow || roster.regularChatsPhase == .unsupported || roster.isMakingBot)
                }
            }
            CommandGroup(after: .sidebar) {
                Button(roster.appMode == .bots ? "Switch to Chats" : "Switch to Bots") { roster.toggleAppMode() }
                    .keyboardShortcut(.tab, modifiers: .control)
                    .disabled(!canMove)
                Button(sidebarToggleTitle) { toggleSidebar() }
                    .keyboardShortcut("b")
                    // Not while a Bots roster that could not be read is held open.
                    .disabled(!canMove || (roster.appMode == .bots && rosterFailed) || roster.isToSignInAgain)
                Button(showsDetails ? "Hide Details" : "Show Details") { showsDetails.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    // A group chat has details too, though it is no bot's or chat's target.
                    .disabled(roster.setupCoversWindow || (roster.currentTarget == nil && roster.showingGroup == nil) || roster.currentTarget?.isDraft == true || panel != nil)
                // Goes to the next item with something unread or waiting on the person, in the roster's order.
                Button("View Unread") {
                    roster.selectNextUnreadInCurrentMode()
                }
                .disabled(!canMove || !roster.canSelectUnreadInCurrentMode())
                Divider()
                Button("Actual Size") { zoom = 1 }
                    .keyboardShortcut("0")
                    .disabled(!canMove || TextZoom.clamped(zoom) == 1)
                Button("Zoom In") { zoom = TextZoom.step(1, from: zoom) }
                    .keyboardShortcut("+")
                    .disabled(!canMove || TextZoom.clamped(zoom) == TextZoom.steps.last.map { CGFloat($0) })
                Button("Zoom Out") { zoom = TextZoom.step(-1, from: zoom) }
                    .keyboardShortcut("-")
                    .disabled(!canMove || TextZoom.clamped(zoom) == TextZoom.steps.first.map { CGFloat($0) })
                Divider()
            }
            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") { panel = panel == .shortcuts ? nil : .shortcuts }
                    .keyboardShortcut("/")
                    .disabled(roster.setupCoversWindow || roster.isMakingBot)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 720)
    }

    private var sidebarToggleTitle: String {
        switch roster.appMode {
        case .bots: isBotsCompact ? "Expand Sidebar" : "Compact Sidebar"
        case .chats: isChatsSidebarHidden ? "Show Sidebar" : "Hide Sidebar"
        }
    }

    private func toggleSidebar() {
        switch roster.appMode {
        case .bots: isBotsCompact.toggle()
        case .chats: isChatsSidebarHidden.toggle()
        }
    }

    /// The roster is up and nothing is open over it, so the keyboard can move between bots.
    private var canMove: Bool { !roster.setupCoversWindow && panel == nil }
    private var rosterFailed: Bool {
        if case .failed = roster.phase { return true }
        return false
    }
    /// A chat is showing, read in, with nothing over it.
    private var hasChat: Bool {
        guard canMove else { return false }
        if let group = roster.showingGroup { return roster.room(for: group).phase == .loaded }
        return roster.currentTarget.map { roster.chat(for: $0).phase == .loaded } == true
    }
}

/// The window's own coordinate space, in which the reaction capsule is placed.
let appWindowSpace = "main window"

struct MainWindow: View {
    let roster: RosterModel
    @Binding var panel: Panel?
    /// The pane beside the chat with the selected bot's or chat's details.
    @Binding var showsDetails: Bool
    /// The Bots roster as a rail of faces.
    @Binding var isBotsCompact: Bool
    /// Whether the Chats sidebar is hidden.
    @Binding var isChatsSidebarHidden: Bool
    /// Asks to rename a bot, and how many the pane has answered; see `DetailsPanel`.
    @State private var renameAsks = 0
    @State private var renamesAnswered = 0
    /// The same for opening the model picker, asked by `/model` in the message box.
    @State private var modelAsksAnswered = 0
    /// Counts openings of the search palette, so each is a fresh one.
    @State private var searchOpens = 0
    /// A bot or regular chat the person has asked to delete, until they confirm or think better of it.
    @State private var deleting: Bot?
    @State private var deletingChat: RegularChat?
    @State private var deletingGroup: GroupChat?
    @State private var deleteProblem: String?
    /// What pin or mark from a row's menu did not stay, and why.
    @State private var menuProblem: (what: String, why: String)?
    /// The reaction picker open in the chat, if one is.
    @State private var reactionPicker: ReactionPickerTarget?
    @State private var previews = SpacePreviews()
    @State private var modeSwitchWatch: Any?
    @State private var modeSwitchGate = ModeSwitchGate()
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        if roster.showsSetup {
            SetupView(roster: roster)
                .ignoresSafeArea()
                // Settings belongs to a gateway; it must not reappear over the next one.
                .onAppear {
                    panel = nil
                    showsDetails = false
                }
        } else if roster.needsProvider && !roster.providerUnsettled {
            ProviderSetupView(roster: roster)
                .ignoresSafeArea()
                .onAppear {
                    panel = nil
                    showsDetails = false
                }
        } else {
            main(theme)
                .overlay {
                    if roster.isSettlingIn {
                        theme.canvas
                            .ignoresSafeArea()
                            .overlay { ProgressView().controlSize(.small) }
                    }
                }
                // Behind the panel nothing takes clicks. Not `disabled`, which would also
                // grey the bots' faces.
                .allowsHitTesting(panel == nil)
                .environment(\.isCovered, panel != nil)
                .environment(\.spacesPresented, panel?.isSpaces == true)
                .accessibilityHidden(panel != nil)
                .coordinateSpace(name: appWindowSpace)
                .onKeyPress(.escape, phases: .down) { _ in
                    guard reactionPicker != nil else { return .ignored }
                    reactionPicker = nil
                    return .handled
                }
                .overlay {
                    if let target = reactionPicker, let chatTarget = roster.currentTarget {
                        reactionOverlay(target, chatTarget: chatTarget)
                            .ignoresSafeArea()
                    }
                }
                .overlay {
                    if let panel {
                        ZStack {
                            Color.black.opacity(scheme == .dark ? 0.5 : 0.2)
                                .onTapGesture { if !roster.isMakingBot { self.panel = nil } }
                            switch panel {
                            case .spaces(let initial, let opening):
                                SpacesPanel(roster: roster, previews: previews, initial: initial,
                                            close: { self.panel = nil })
                                    .id(opening)
                            case .settings(let page): SettingsView(roster: roster, page: page) { self.panel = nil }
                            case .shortcuts: ShortcutsView { self.panel = nil }
                            // Closes itself only: by the time a bot is made, another panel may be up.
                            case .newBot: NewBotView(roster: roster) { if self.panel == .newBot { self.panel = nil } }.id(roster.loadCount)
                            case .newGroup: NewGroupView(roster: roster) { if self.panel == .newGroup { self.panel = nil } }
                            case .search:
                                SearchView(roster: roster, showsDetails: showsDetails) { item in
                                    guard self.panel == .search else { return }
                                    self.panel = nil
                                    switch item {
                                    case .bot(let id):
                                        roster.appMode = .bots
                                        roster.selectedID = id
                                    case .group(let id):
                                        if let group = roster.groups.first(where: { $0.id == id }) { roster.show(group) }
                                    case .chat(let id):
                                        roster.openSearchHit(id)
                                    case .newBot: self.panel = .newBot
                                    case .newChat: roster.startNewRegularChat()
                                    case .switchMode(let mode): roster.appMode = mode
                                    case .settings: self.panel = .settings()
                                    case .details: showsDetails.toggle()
                                    case .rename:
                                        if roster.currentTarget?.isDraft != true {
                                            renameAsks += 1
                                            showsDetails = true
                                        }
                                    case nil: break
                                    }
                                }
                                // Afresh each time it opens, even if the last one is still fading out.
                                .id(searchOpens)
                            }
                        }
                        .ignoresSafeArea()
                        .transition(.opacity)
                    }
                }
                .environment(\.openSpaces, OpenSpaces(panel: $panel))
                .animation(.easeOut(duration: 0.15), value: panel)
                .onChange(of: panel) { was, now in
                    if now != nil { reactionPicker = nil }
                    if case .spaces(let initial, _) = now, was?.isSpaces != true {
                        Telemetry.shared.record(.spacesOpened(source: initial == nil ? .sidebar : .card))
                    } else if was?.isSpaces == true, now?.isSpaces != true {
                        Telemetry.shared.record(.spacesClosed)
                    }
                    switch now {
                    case .search:
                        searchOpens += 1
                        // The composer would keep the caret, and the keys, behind the panel.
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    case .settings, .shortcuts, .spaces:
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    case .newBot, .newGroup:
                        break
                    case nil:
                        // However the panel closed, back to typing in the chat that is showing.
                        if let target = roster.currentTarget { roster.chat(for: target).focus() }
                    }
                }
                .onChange(of: panel?.isSpaces == true) { look() }
                .onChange(of: roster.loadCount) {
                    previews.clear()
                    CardCalendar.shared.reset()
                    if panel?.isSpaces == true { panel = nil }
                }
                .onChange(of: roster.appMode) {
                    reactionPicker = nil
                    if roster.currentTarget?.isDraft == true { showsDetails = false }
                }
                .onChange(of: roster.chatSelection) { _, now in
                    reactionPicker = nil
                    if now == .draft { showsDetails = false }
                }
                // A chat is read when it is showing and the app is in front, not behind another.
                // A window closed or in the Dock is not being looked at either.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    look()
                    TelemetryModel.shared.appBecameActive()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    look()
                    TelemetryModel.shared.flush()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    TelemetryModel.shared.flush()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in look() }
                .onChange(of: roster.phase == .loaded && !roster.setupCoversWindow && !roster.isSettlingIn && panel == nil, initial: true) { _, ready in
                    TelemetryModel.shared.considerPrompt(isReady: ready)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in look() }
                .onChange(of: panel == nil && !roster.setupCoversWindow, initial: true) {
                    modeSwitchGate.canMove = panel == nil && !roster.setupCoversWindow
                }
                .onAppear {
                    look()
                    if let modeSwitchWatch { NSEvent.removeMonitor(modeSwitchWatch) }
                    let gate = modeSwitchGate
                    let roster = roster
                    modeSwitchWatch = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
                        guard gate.canMove,
                              event.keyCode == 48,
                              held == .control || held == [.control, .shift],
                              NSApp.modalWindow == nil,
                              let window = event.window,
                              window.isKeyWindow,
                              window.canBecomeMain,
                              window.attachedSheet == nil
                        else { return event }
                        roster.toggleAppMode()
                        return nil
                    }
                }
                .onDisappear {
                    roster.isLookedAt = false
                    if let modeSwitchWatch { NSEvent.removeMonitor(modeSwitchWatch) }
                    modeSwitchWatch = nil
                }
                // The reference's other way to search, and its ways between bots, kept off
                // the menus as the reference keeps them. Not there at all under a panel, so
                // its fields have the keys (⌥↑ moves the caret there).
                .background { if panel == nil && !roster.setupCoversWindow { keys } }
        }
    }

    /// Shortcuts with no menu item: they are listed in Keyboard Shortcuts (⌘/).
    private var keys: some View {
        ZStack {
            Button("Search") { panel = .search }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            ForEach(1..<10) { place in
                Button("Go to \(place)") {
                    switch roster.appMode {
                    case .bots:
                        // The bots, and after them the groups, as the sidebar lists them.
                        if let id = BotOrder.bot(at: place, in: roster.order) { roster.selectedID = id }
                        else if let group = roster.groups.dropFirst(place - 1 - roster.order.count).first, place > roster.order.count {
                            roster.show(group)
                        }
                    case .chats:
                        if let id = BotOrder.bot(at: place, in: roster.regularOrder) { roster.selectRegularChat(id) }
                    }
                }
                .keyboardShortcut(KeyEquivalent(Character("\(place)")))
            }
            Button("Previous Item") { stepSelection(-1) }
                .keyboardShortcut(.upArrow, modifiers: .option)
            Button("Next Item") { stepSelection(1) }
                .keyboardShortcut(.downArrow, modifiers: .option)
            Button("Back") { roster.goBackInCurrentMode() }
                .keyboardShortcut("[")
            Button("Forward") { roster.goForwardInCurrentMode() }
                .keyboardShortcut("]")
            Button("Focus Chat") { if let target = roster.currentTarget { roster.chat(for: target).focus() } }
                .keyboardShortcut("i")
            // ⌘= as well as ⌘+, which on most keyboards needs Shift.
            Button("Zoom In") { zoom = TextZoom.step(1, from: zoom) }
                .keyboardShortcut("=")
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func stepSelection(_ delta: Int) {
        switch roster.appMode {
        case .bots:
            if let id = BotOrder.step(delta, from: roster.selectedID, in: roster.order) { roster.selectedID = id }
        case .chats:
            if delta > 0, roster.chatSelection == .draft, let first = roster.regularOrder.first {
                roster.selectRegularChat(first)
            } else if let id = BotOrder.step(delta, from: roster.chatSelection?.sessionID, in: roster.regularOrder) {
                roster.selectRegularChat(id)
            }
        }
    }

    @AppStorage(TextZoom.key) private var zoom = 1.0
    /// How wide the bot's or chat's name over the chat is, for the find pill beside it.
    @State private var pillWidth: CGFloat = 160

    /// The roster as a rail, unless it could not be read: what went wrong, and Try Again,
    /// need the open roster's room.
    private var showsRail: Bool {
        if case .failed = roster.phase { return false }
        return roster.appMode == .bots && isBotsCompact
    }

    private var botsRosterFailed: Bool {
        if case .failed = roster.phase { return true }
        return false
    }

    private var hidesChatsSidebar: Bool {
        roster.appMode == .chats && isChatsSidebarHidden && !roster.isToSignInAgain
    }

    /// Whether the chat on screen can be seen: the app in front, with a window of its own
    /// showing. Asked a moment later, once the system has finished what it was announcing.
    private func look() {
        Task { @MainActor in
            let was = roster.isLookedAt
            roster.isLookedAt = panel?.isSpaces != true && NSApp.isActive && NSApp.windows.contains { $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized }
            if roster.isLookedAt, !was { roster.cameToFront() }
        }
    }

    /// A click anywhere outside the capsule closes it, as a popover's would.
    private func reactionOverlay(_ target: ReactionPickerTarget, chatTarget: ChatTarget) -> some View {
        ZStack {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { reactionPicker = nil }
            GeometryReader { space in
                let width = ReactionCapsule.width
                let height = ReactionCapsule.height
                let leading: CGFloat = roster.appMode == .chats
                    ? (hidesChatsSidebar ? 0 : RosterView.width + 1)
                    : ((showsRail ? RosterView.compactWidth : RosterView.width) + 1)
                let detailsOpen = showsDetails && !chatTarget.isDraft
                let trailing = detailsOpen ? DetailsPanel.width + 1 : 0
                let minX = leading + 8 + width / 2
                let maxX = max(minX, space.size.width - trailing - 8 - width / 2)
                let x = min(max(target.anchor.minX - 4 + width / 2, minX), maxX)
                let aboveTop = target.anchor.minY - 8 - height
                let belowTop = target.anchor.maxY + 8
                // The bot's name pill owns the top 56 points; the composer owns the bottom.
                let minTop: CGFloat = 56
                let maxTop = max(minTop, space.size.height - 70 - height)
                let useAbove = aboveTop >= minTop || belowTop > maxTop
                let top = min(max(useAbove ? aboveTop : belowTop, minTop), maxTop)
                ReactionCapsule(row: target.row, target: chatTarget, roster: roster) {
                    reactionPicker = nil
                }
                .background {
                    // Escape closes it wherever the caret is, as a popover's would.
                    Button("Close") { reactionPicker = nil }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
                .position(x: x, y: top + height / 2)
            }
        }
    }

    private func main(_ theme: Theme) -> some View {
        HStack(spacing: 0) {
            // Where the person is to sign in again, whichever list was up says so.
            if roster.appMode == .bots || roster.isToSignInAgain {
                RosterView(
                    roster: roster, openSettings: { panel = .settings() }, newBot: { panel = .newBot }, search: { panel = .search },
                    rename: { bot in
                        roster.selectedID = bot.id
                        renameAsks += 1
                        showsDetails = true
                    },
                    delete: { deleting = $0 },
                    newGroup: { panel = .newGroup },
                    renameGroup: { group in
                        roster.show(group)
                        renameAsks += 1
                        showsDetails = true
                    },
                    deleteGroup: { deletingGroup = $0 },
                    isCompact: showsRail,
                    toggleCompact: { isBotsCompact.toggle() },
                    report: { menuProblem = (what: $0, why: $1) }
                )
                    .frame(width: showsRail ? RosterView.compactWidth : RosterView.width)
                    .background(theme.sidebar)
                    // Over the chat, so the card beside the main bot's tile is not hidden by it.
                    .zIndex(1)
                SidebarDivider(
                    canDrag: !botsRosterFailed,
                    isCollapsed: showsRail,
                    onCollapse: { isBotsCompact = true },
                    onExpand: { isBotsCompact = false },
                    onDoubleClick: { isBotsCompact.toggle() }
                )
                    .zIndex(0.5)
            } else if !hidesChatsSidebar {
                ChatsSidebarView(
                    roster: roster,
                    openSettings: { panel = .settings() },
                    search: { panel = .search },
                    rename: { chat in
                        roster.selectRegularChat(chat.id)
                        renameAsks += 1
                        showsDetails = true
                    },
                    delete: { deletingChat = $0 },
                    report: { menuProblem = (what: $0, why: $1) }
                )
                    .frame(width: RosterView.width)
                    .background(theme.sidebar)
                    .zIndex(1)
                SidebarDivider(
                    canDrag: true,
                    isCollapsed: false,
                    onCollapse: { isChatsSidebarHidden = true },
                    onExpand: { isChatsSidebarHidden = false },
                    onDoubleClick: { isChatsSidebarHidden.toggle() }
                )
                    .zIndex(0.5)
            }
            ZStack(alignment: .top) {
                theme.canvas
                if let group = roster.showingGroup {
                    GroupChatView(group: group, roster: roster)
                        .id("group-\(group.id)")
                    WhenHovered { isHovered in
                        Button {
                            showsDetails.toggle()
                        } label: {
                            GroupPill(group: group, looks: group.members.compactMap { roster.bot(in: $0) }.map { roster.look(for: $0) }, isHovered: isHovered)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(group.name), details")
                    .help("Details")
                    .padding(.top, 10)
                    .padding(.horizontal, 24)
                }
                if let target = roster.currentTarget {
                    ChatView(
                        target: target,
                        roster: roster,
                        reactionPicker: $reactionPicker,
                        openBrowserSettings: { panel = .settings(.browser) }
                    )
                        // A fresh view per chat; draft promotion keeps its `viewID`.
                        .id(roster.chat(for: target).viewID)
                        .environment(\.pillWidth, target.isDraft ? 0 : pillWidth)
                    if !target.isDraft {
                        // Watched from outside the button: inside its label the pointer is not told of.
                        WhenHovered { isHovered in
                            Button {
                                showsDetails.toggle()
                            } label: {
                                switch target.kind {
                                case .bot(let bot):
                                    BotPill(bot: bot, look: roster.look(for: bot), isHovered: isHovered)
                                case .regular(let chat):
                                    ChatPill(title: roster.rowTitle(for: chat), isHovered: isHovered)
                                case .draft:
                                    EmptyView()
                                }
                            }
                            // For the find pill, which keeps clear of it.
                            .onGeometryChange(for: CGFloat.self, of: \.size.width) { pillWidth = $0 }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(target.displayTitle), details")
                        .help("Details")
                        .padding(.top, 10)
                        .padding(.horizontal, hidesChatsSidebar ? (roster.connectionIssue == nil ? 172 : 212) : 24)
                    }
                }
                if hidesChatsSidebar {
                    HStack(spacing: 8) {
                        RoundButton(symbol: "sidebar.left", label: "Show Sidebar") { isChatsSidebarHidden = false }
                            .overlay(alignment: .topTrailing) {
                                if roster.botsNeedAttention || roster.chatsNeedAttention {
                                    Circle().fill(theme.unread).frame(width: 7, height: 7)
                                        .offset(x: 1, y: -1)
                                        .allowsHitTesting(false)
                                }
                            }
                        if panel == nil, roster.connectionIssue != nil {
                            ConnectionStatus(roster: roster, compact: true)
                        }
                        RoundButton(symbol: "square.and.pencil", label: "New Chat") {
                            roster.startNewRegularChat()
                        }
                        .disabled(roster.phase != .loaded || roster.regularChatsPhase == .unsupported)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.leading, 84)
                    .padding(.top, 10)
                }
            }
            if showsDetails, let group = roster.showingGroup {
                theme.hairline.frame(width: 1)
                GroupDetailsPanel(
                    group: group, roster: roster, renameAsks: renameAsks, renamesAnswered: $renamesAnswered,
                    requestDelete: { deletingGroup = $0 }
                ) { showsDetails = false }
                    .id("group-\(group.id)")
                    .transition(.move(edge: .trailing))
            }
            if showsDetails, let target = roster.currentTarget, !target.isDraft {
                theme.hairline.frame(width: 1)
                switch target.kind {
                case .bot(let bot):
                    DetailsPanel(
                        bot: bot, roster: roster, renameAsks: renameAsks, renamesAnswered: $renamesAnswered,
                        modelAsks: roster.modelPickAsks, modelAsksAnswered: $modelAsksAnswered
                    ) { showsDetails = false }
                        // A fresh pane per bot, so a name half typed is saved to the bot it was for.
                        .id(bot.id)
                        .transition(.move(edge: .trailing))
                case .regular(let chat):
                    ChatDetailsPanel(
                        chat: chat, roster: roster, renameAsks: renameAsks, renamesAnswered: $renamesAnswered,
                        modelAsks: roster.modelPickAsks, modelAsksAnswered: $modelAsksAnswered,
                        requestDelete: { deletingChat = $0 },
                        close: { showsDetails = false },
                        report: { menuProblem = (what: $0, why: $1) }
                    )
                        .id(chat.id)
                        .transition(.move(edge: .trailing))
                case .draft:
                    EmptyView()
                }
            }
        }
        .animation(.easeOut(duration: 0.25), value: showsDetails)
        .animation(.easeOut(duration: 0.2), value: showsRail)
        .animation(.easeOut(duration: 0.2), value: hidesChatsSidebar)
        // `/model` and `/reasoning` in the message box, with nothing after them.
        .onChange(of: roster.detailsAsks) {
            if roster.currentTarget?.isDraft != true { showsDetails = true }
        }
        // Clicking a system notification closes any panel over the chat so the question shows,
        // unless a bot is mid-creation (whose dialog holds its retry state).
        .onChange(of: roster.notificationOpens) { if !roster.isMakingBot { panel = nil } }
        .ignoresSafeArea()
        .confirmationDialog(
            "Delete \(deleting?.title ?? "this bot")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { bot in
            Button("Delete", role: .destructive) {
                Task { deleteProblem = await roster.delete(bot) }
            }
        } message: { _ in
            Text("The bot, its chat, its memory and its routines are removed from the gateway. This can't be undone.")
        }
        .confirmationDialog(
            "Delete “\(deletingChat.map(roster.rowTitle(for:)) ?? "this chat")”?",
            isPresented: Binding(get: { deletingChat != nil }, set: { if !$0 { deletingChat = nil } }),
            presenting: deletingChat
        ) { chat in
            Button("Delete", role: .destructive) {
                Task {
                    if let trouble = await roster.deleteRegularChat(chat) {
                        menuProblem = (what: "Couldn't delete chat", why: trouble)
                    }
                }
            }
        } message: { _ in
            Text("This conversation is removed from the gateway. This can't be undone.")
        }
        .confirmationDialog(
            "Delete “\(deletingGroup?.name ?? "this group")”?",
            isPresented: Binding(get: { deletingGroup != nil }, set: { if !$0 { deletingGroup = nil } }),
            presenting: deletingGroup
        ) { group in
            Button("Delete", role: .destructive) {
                Task {
                    if let trouble = await roster.delete(group) {
                        menuProblem = (what: "Couldn't delete \(group.name)", why: trouble)
                    }
                }
            }
        } message: { _ in
            Text("The group and everything said in it are removed from the gateway. Its bots are kept. This can't be undone.")
        }
        .alert(roster.cannotDeleteBots ? "This gateway can't delete bots" : "Couldn't delete the bot", isPresented: Binding(get: { deleteProblem != nil }, set: { if !$0 { deleteProblem = nil } })) {
            Button("OK") { deleteProblem = nil }
        } message: {
            Text(deleteProblem ?? "")
        }
        .alert(menuProblem?.what ?? "", isPresented: Binding(get: { menuProblem != nil }, set: { if !$0 { menuProblem = nil } })) {
            Button("OK") { menuProblem = nil }
        } message: {
            Text(menuProblem?.why ?? "")
        }
    }
}

/// The bot's avatar and name, floating over the top of its chat.
struct BotPill: View {
    let bot: Bot
    let look: AvatarLook
    /// Under the pointer it lightens and opens out to show where it leads, as the
    /// reference's does.
    var isHovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Group {
            HStack(spacing: 8) {
                BotAvatar(look, size: 22)
                Text(bot.title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                if isHovered {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 14)
            .frame(height: 38)
            .background(isHovered ? theme.controlHover : theme.control, in: Capsule())
            .overlay(Capsule().strokeBorder(theme.hairline))
            .shadow(color: theme.floatShadow, radius: 6, y: 2)
        }
    }
}

/// The regular chat's title floating over the top of the conversation.
struct ChatPill: View {
    let title: String
    var isHovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 340)
            if isHovered {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(isHovered ? theme.controlHover : theme.control, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 6, y: 2)
    }
}

/// What can be open over the window.
enum Panel: Equatable {
    case settings(SettingsPage = .server)
    case newBot
    case newGroup
    case search
    case shortcuts
    case spaces(SpacePanel?, UUID = UUID())

    var isSpaces: Bool {
        if case .spaces = self { return true }
        return false
    }
}

/// 1pt hairline between the sidebar and chat that can be dragged or double-clicked to
/// collapse or expand the sidebar.
private struct SidebarDivider: View {
    let canDrag: Bool
    let isCollapsed: Bool
    let onCollapse: () -> Void
    let onExpand: () -> Void
    let onDoubleClick: () -> Void

    @State private var isHovered = false
    @State private var isDragging = false
    @State private var cursorPushed = false
    @State private var committedThisDrag = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isCovered) private var isCovered

    private var activeDrag: Bool { canDrag && !isCovered }

    var body: some View {
        let theme = Theme(scheme)
        let lit = activeDrag && (isHovered || isDragging)
        Rectangle()
            .fill(lit ? theme.secondaryText.opacity(0.45) : theme.hairline)
            .frame(width: 1)
            .overlay {
                if activeDrag {
                    Color.clear
                        .frame(width: 8)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            isHovered = hovering
                            syncCursor()
                        }
                        .onTapGesture(count: 2) {
                            onDoubleClick()
                        }
                        .gesture(
                            DragGesture(minimumDistance: 6, coordinateSpace: .named(appWindowSpace))
                                .onChanged { value in
                                    if !isDragging {
                                        isDragging = true
                                        committedThisDrag = false
                                        syncCursor()
                                    }
                                    guard !committedThisDrag else { return }
                                    let dx = value.translation.width
                                    if !isCollapsed, dx <= -52 {
                                        committedThisDrag = true
                                        onCollapse()
                                    } else if isCollapsed, dx >= 52 {
                                        committedThisDrag = true
                                        onExpand()
                                    }
                                }
                                .onEnded { _ in
                                    isDragging = false
                                    committedThisDrag = false
                                    syncCursor()
                                }
                        )
                }
            }
            .onChange(of: activeDrag) {
                if !activeDrag {
                    isHovered = false
                    isDragging = false
                    committedThisDrag = false
                }
                syncCursor()
            }
            .onDisappear {
                isHovered = false
                isDragging = false
                committedThisDrag = false
                if cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
    }

    private func syncCursor() {
        let wants = activeDrag && (isHovered || isDragging)
        if wants, !cursorPushed {
            NSCursor.resizeLeftRight.push()
            cursorPushed = true
        } else if !wants, cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }
}

/// Read afresh on each `⌃Tab` key press so panels and setup stay respected.
@MainActor
private final class ModeSwitchGate {
    var canMove = false
}
