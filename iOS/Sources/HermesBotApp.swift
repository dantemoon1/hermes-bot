import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import Network

@main
struct HermesBotApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var roster: RosterModel
    @State private var push: PushModel
    /// Holds brief background time synchronously when a send begins so an immediate Send → Lock finishes delivering to Hermes.
    @State private var sendHold: TrackHold

    init() {
        // Copies written for a preview or a share sheet that the app was ended over.
        FilePreview.sweep()
        #if DEBUG && targetEnvironment(simulator)
        // An isolated run against Tools/fake-gateway.py, without touching saved credentials.
        let port = UserDefaults.standard.integer(forKey: "pretendPort")
        let roster: RosterModel
        if UserDefaults.standard.bool(forKey: "HermieSetupFixture") {
            if UserDefaults.standard.bool(forKey: "HermieJourneyFixture"),
               UserDefaults.standard.bool(forKey: "HermieLoopbackGateway") {
                try? SampleOwner.exportPublicKey()
            }
            let name = "Hermie.setup.\(UUID())"
            let args = ProcessInfo.processInfo.arguments
            let synced = args.dropLast().contains("-syncedGateways") ? SyncedGatewayStore.forApp() : nil
            roster = RosterModel(store: GatewayStore(suite: name, service: name), readsEnvironment: false, synced: synced)
        } else if (1024...65535).contains(port) {
            roster = RosterModel(gateway: ("127.0.0.1:\(port)", "demo"), readsEnvironment: false)
        } else {
            roster = RosterModel(synced: .forApp())
        }
        #else
        let roster = RosterModel(synced: .forApp())
        #endif
        let sendHold = TrackHold(name: "Hermie.SendHold")
        roster.didMessageBot = { ShareBridge.shared.sent(to: $0) }
        roster.revokeSharing = { ShareBridge.shared.disconnect() }
        roster.onOutboundSendStart = { sendHold.hold("outbound") }
        _roster = State(initialValue: roster)
        _sendHold = State(initialValue: sendHold)
        _push = State(initialValue: PushModel(
            roster: roster, store: PhoneNotifications.store, phone: PhoneNotifications.shared.phone, plugin: PhoneNotifications.plugin))
        let platform: TelemetryPlatform = UIDevice.current.userInterfaceIdiom == .pad ? .ipados : .ios
        TelemetryModel.shared.configure(
            platform: platform,
            syncedPreference: SyncedKeychain.forPreferences()
        )
    }

    var body: some Scene {
        WindowGroup {
            Root(roster: roster, push: push, sendHold: sendHold)
                .environment(push)
                .task {
                    if roster.phase != .loaded { await roster.load() }
                    #if DEBUG && targetEnvironment(simulator)
                    if UserDefaults.standard.bool(forKey: "HermieConnectionsFixture") {
                        await roster.startSampleConnections()
                    }
                    #endif
                }
        }
    }
}

/// A notification's decision, and whether the chat it leads to can open yet.
private struct DecisionWait: Equatable {
    let pending: PhoneNotifications.PendingDecision?
    let loaded: Bool
}

/// Setup until a gateway is known, then the bots.
struct Root: View {
    let roster: RosterModel
    let push: PushModel
    let sendHold: TrackHold
    @State private var activities = LiveWorkModel()
    /// Live Activities' scope for the connection in use, resolved for each one.
    @State private var workScope: WorkScope?
    /// Tracks whether the async `startDeviceSources` check has settled for the current `loadCount`
    /// so the telemetry prompt never races `DeviceInvitation`.
    @State private var deviceSetupCheckedLoad: Int?
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    /// On an iPad another app's window can be the one in use, with ours active all the while.
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let theme = Theme(scheme)
        let loaded = roster.phase == .loaded
        let showingTelemetryPrompt = TelemetryModel.shared.isShowingPrompt
        let deviceSetupSettled = deviceSetupCheckedLoad == roster.loadCount && roster.deviceConnections?.finishedSetup != false
        let telemetryPromptReady = loaded
            && !roster.showsSetup
            && !roster.needsProvider
            && !roster.isSettlingIn
            && deviceSetupSettled
            && PhoneNotifications.shared.catchUpRequested == nil
            && PhoneNotifications.shared.tapped == nil
        let connection = loaded ? "\(roster.loadCount):\(roster.connectionGeneration)" : nil
        let scope = loaded ? workScope?.current(load: roster.loadCount, connection: roster.connectionGeneration) : nil
        let snapshot = LiveWorkModel.Snapshot(phase: roster.phase, gateway: scope,
                                              work: roster.conversationWork, phone: push.activityRegistration, scene: scenePhase)
        let decisionWait = DecisionWait(pending: PhoneNotifications.shared.pendingDecision, loaded: loaded)
        Group {
            if roster.showsSetup {
                ConnectScreen(roster: roster)
                    .onAppear { roster.isLookedAt = false }
            } else if roster.needsProvider && !roster.providerUnsettled {
                // A gateway that cannot run a model yet asks for a provider first.
                ProviderSetupScreen(roster: roster)
                    .onAppear { roster.isLookedAt = false }
            } else {
                RosterScreen(roster: roster, covered: roster.isSettlingIn)
                    .fullScreenCover(isPresented: Binding(get: {
                        roster.deviceConnections?.finishedSetup == false
                    }, set: { if !$0 { roster.deviceConnections?.finishedSetup = true } })) {
                        if let sources = roster.deviceConnections { DeviceInvitation(connections: sources) }
                    }
                    .sheet(isPresented: Binding(get: {
                        showingTelemetryPrompt
                    }, set: { if !$0 { TelemetryModel.shared.dismissPromptIfUnanswered() } })) {
                        TelemetryPromptSheet(model: TelemetryModel.shared)
                    }
                    .onChange(of: telemetryPromptReady, initial: true) { _, ready in
                        TelemetryModel.shared.considerPrompt(isReady: ready)
                    }
                    .task(id: roster.phase == .loaded ? roster.loadCount : nil) {
                        guard roster.phase == .loaded else { return }
                        let currentLoad = roster.loadCount
                        defer {
                            if !Task.isCancelled, roster.loadCount == currentLoad {
                                deviceSetupCheckedLoad = currentLoad
                            }
                        }
                        let invite = roster.inviteDeviceSources
                        var sample = false
                        var store: DeviceSourceStore = AppleDeviceSources()
                        #if DEBUG && targetEnvironment(simulator)
                        if roster.gatewayIsFixed && UserDefaults.standard.bool(forKey: "HermieCompanionFixture") {
                            sample = true
                            store = ExampleSources()
                        } else if roster.gatewayIsFixed {
                            guard UserDefaults.standard.bool(forKey: "HermieAppleSources") else { return }
                        }
                        #endif
                        let effectiveInvite: Bool = {
                            #if DEBUG && targetEnvironment(simulator)
                            if roster.gatewayIsFixed && UserDefaults.standard.bool(forKey: "HermieCompanionFixture") {
                                return !UserDefaults.standard.bool(forKey: "SkipDeviceInvite")
                            } else if roster.gatewayIsFixed {
                                return true
                            }
                            #endif
                            return invite
                        }()
                        var folder = URL.applicationSupportDirectory.appending(path: "DeviceAccess", directoryHint: .isDirectory)
                        do {
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            var values = URLResourceValues()
                            values.isExcludedFromBackup = true
                            try folder.setResourceValues(values)
                        } catch { return }
                        await roster.startDeviceSources(store, folder: sample ? nil : folder, invite: effectiveInvite)
                        guard !Task.isCancelled, let sources = roster.deviceConnections else { return }
                        roster.inviteDeviceSources = false
                        guard !sources.isSample else { return }
                        sources.active = scenePhase == .active
                        if sources.companion == nil {
                            let phone = PhoneFeatures(sources: sources, roster: roster, sample: sample)
                            sources.companion = phone
                            if !sample {
                                sources.phoneToolHandler = { [weak sources, weak phone] request, valid in
                                    guard let sources, let phone else { return nil }
                                    return await PhoneToolEngine.handle(request, sources: sources, phone: phone, valid: valid)
                                }
                                sources.phoneBrowserHandler = { [weak sources] request, valid in
                                    guard let sources else { return nil }
                                    return await PhoneBrowserEngine.shared.handle(request, sources: sources, valid: valid)
                                }
                                sources.onPhoneBrowserDisabled = { scopeKey, closeLiveViews in
                                    PhoneBrowserEngine.shared.handleScopeDisabled(scopeKey: scopeKey, closeLiveViews: closeLiveViews)
                                }
                                roster.onClearPhoneBrowserData = { scopeKey, profiles in
                                    await PhoneBrowserEngine.shared.clearAllData(scopeKey: scopeKey, profiles: profiles)
                                }
                            }
                        }
                        if sources.active { sources.companion?.refresh() }
                    }
                    .task(id: roster.phase == .loaded ? "\(roster.loadCount):\(roster.connectionGeneration)" : nil) {
                        guard roster.phase == .loaded else { return }
                        await roster.retryPendingDeviceSources()
                        if !Task.isCancelled, let sources = roster.deviceConnections, !sources.isSample, sources.companion == nil {
                            sources.active = scenePhase == .active
                            let phone = PhoneFeatures(sources: sources, roster: roster, sample: false)
                            sources.companion = phone
                            sources.phoneToolHandler = { [weak sources, weak phone] request, valid in
                                guard let sources, let phone else { return nil }
                                return await PhoneToolEngine.handle(request, sources: sources, phone: phone, valid: valid)
                            }
                            sources.phoneBrowserHandler = { [weak sources] request, valid in
                                guard let sources else { return nil }
                                return await PhoneBrowserEngine.shared.handle(request, sources: sources, valid: valid)
                            }
                            sources.onPhoneBrowserDisabled = { scopeKey, closeLiveViews in
                                PhoneBrowserEngine.shared.handleScopeDisabled(scopeKey: scopeKey, closeLiveViews: closeLiveViews)
                            }
                            roster.onClearPhoneBrowserData = { scopeKey, profiles in
                                await PhoneBrowserEngine.shared.clearAllData(scopeKey: scopeKey, profiles: profiles)
                            }
                            if sources.active { sources.companion?.refresh() }
                        }
                        #if DEBUG && targetEnvironment(simulator)
                        if roster.gatewayIsFixed && UserDefaults.standard.bool(forKey: "HermieCompanionFixture") { return }
                        #endif
                        await roster.macLink.prepare(roster)
                    }
                    .overlay {
                        // Whether the gateway has a provider is still being asked, or a
                        // gateway the person's other devices use is being connected to:
                        // nothing shows that the answer might take away.
                        if roster.isSettlingIn {
                            theme.canvas.ignoresSafeArea().overlay { ProgressView() }
                        }
                    }
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            var previous: NWPath?
            for await path in NWPathMonitor() {
                guard !Task.isCancelled else { return }
                defer { previous = path }
                guard let previous, previous != path, path.status == .satisfied else { continue }
                // A path change can revive the server even after a long outage.
                // The path alone never establishes that Hermes is reachable.
                roster.cameToFront()
            }
        }
        .modifier(ShareIntegration(roster: roster, scene: scenePhase))
        .background(theme.canvas.ignoresSafeArea())
        .tint(theme.text)
        .preferredColorScheme(appearance.scheme)
        // Each connection: the URL-independent Live Activity scope (the same on LAN and Tailscale
        // for both token and signed-in accounts), and notifications verified if this load has not
        // yet completed registration.
        .task(id: connection) {
            guard roster.phase == .loaded else { return }
            let load = roster.loadCount, generation = roster.connectionGeneration
            if push.needsConnectionCheck { Task { await push.connected() } }
            let found = await roster.liveWorkScope()
            guard !Task.isCancelled, roster.loadCount == load, roster.connectionGeneration == generation else { return }
            workScope = WorkScope.resolve(found: found, kept: workScope, load: load, connection: generation,
                                          address: roster.gatewayAddress)
        }
        // Counted from when the chat can open, so a slow cold launch or failover never expires it first.
        .task(id: decisionWait) {
            guard decisionWait.loaded, let pending = decisionWait.pending else { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            if PhoneNotifications.shared.pendingDecision == pending { PhoneNotifications.shared.pendingDecision = nil }
        }
        .onOpenURL { url in
            if url.absoluteString == "hermie-work://catch-up" {
                if !roster.showsSetup { PhoneNotifications.shared.catchUpRequested = .now }
            } else if let ref = CardCalendarEvent.reference(from: url) {
                if !roster.showsSetup {
                    if let destination = CardCalendarEvent.target(from: url) {
                        // Works across cold launches, second devices, and older pages: RosterScreen
                        // waits for bots/chats to load, opens the conversation, and RevealPendingCard pages to the card.
                        PhoneNotifications.shared.pendingDecision = .init(target: destination, card: ref)
                        PhoneNotifications.shared.tapped = destination
                    } else if let bot = roster.bots.first(where: { roster.openChat(for: ChatTarget($0))?.cardRow(ref) != nil }) {
                        PhoneNotifications.shared.pendingDecision = .init(target: .bot(bot.id), card: ref)
                        PhoneNotifications.shared.tapped = .bot(bot.id)
                    }
                }
            } else { activities.open(url, on: roster) }
        }
        .onChange(of: roster.loadCount) {
            CardCalendar.shared.reset()
        }
        .onChange(of: roster.hasOutboundSend, initial: true) { _, sending in
            if sending { sendHold.hold("outbound") } else { sendHold.release("outbound") }
        }
        .onChange(of: snapshot, initial: true) {
            activities.onDeviceUnknown = { await push.ensureRegisteredForActivity() }
            activities.reconcile(snapshot, on: roster)
        }
        .onChange(of: scenePhase == .active && appearsActive, initial: true) { _, isInFront in
            if isInFront { roster.cameToFront() }
        }
        // Notifications follow the gateway: registered again each time it is connected (above), as
        // what they need may have changed, and turned off when it is left.
        .onChange(of: roster.phase, initial: true) {
            switch roster.phase {
            case .needsSetup:
                workScope = nil
                push.disconnected()
                PhoneNotifications.shared.tapped = nil
                PhoneNotifications.shared.pendingDecision = nil
                CardCalendar.shared.reset()
            default: break
            }
        }
        .onAppear {
            if roster.deviceAccessFolder == nil {
                roster.deviceAccessFolder = URL.applicationSupportDirectory.appending(path: "DeviceAccess", directoryHint: .isDirectory)
            }
            if roster.onClearPhoneBrowserData == nil {
                roster.onClearPhoneBrowserData = { scopeKey, profiles in
                    await PhoneBrowserEngine.shared.clearAllData(scopeKey: scopeKey, profiles: profiles)
                }
            }
        }
        .onChange(of: scenePhase, initial: true) {
            // Face ID, Password AutoFill, and Apple authorization sheets briefly set `.inactive`;
            // keep the in-app browser alive during `.inactive` and cancel only on `.background`.
            PhoneBrowserEngine.shared.setAppActive(scenePhase != .background)
            if let sources = roster.deviceConnections {
                // Apple's authorization sheets temporarily make the app inactive.
                if scenePhase == .background { sources.active = false }
                if scenePhase == .active {
                    sources.active = true
                    sources.refreshPermissions()
                    sources.companion?.refresh()
                }
            }
            if scenePhase == .background {
                PhoneNotifications.shared.catchUpRequested = nil
                var bgID: UIBackgroundTaskIdentifier = .invalid
                let endTask: @MainActor () -> Void = {
                    guard bgID != .invalid else { return }
                    let id = bgID
                    bgID = .invalid
                    UIApplication.shared.endBackgroundTask(id)
                }
                bgID = UIApplication.shared.beginBackgroundTask(withName: "Hermie.TelemetryFlush") {
                    MainActor.assumeIsolated { endTask() }
                }
                TelemetryModel.shared.flush {
                    Task { @MainActor in endTask() }
                }
            }
            guard scenePhase == .active else { return }
            TelemetryModel.shared.appBecameActive()
            Task { await push.opened() }
        }
        .sheet(isPresented: Binding(
            get: { PhoneBrowserEngine.shared.presentedKey != nil },
            set: { if !$0 { PhoneBrowserEngine.shared.presentedKey = nil } }
        )) {
            if let key = PhoneBrowserEngine.shared.presentedKey {
                PhoneBrowserSheet(key: key)
                    .id(key)
            }
        }
    }
}
