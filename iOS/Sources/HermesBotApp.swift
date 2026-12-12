import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

@main
struct HermesBotApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var roster: RosterModel
    @State private var push: PushModel

    init() {
        // Copies written for a preview or a share sheet that the app was ended over.
        FilePreview.sweep()
        let roster = RosterModel(synced: .forApp())
        _roster = State(initialValue: roster)
        _push = State(initialValue: PushModel(
            roster: roster, store: PhoneNotifications.store, phone: PhoneNotifications.shared.phone, plugin: PhoneNotifications.plugin))
    }

    var body: some Scene {
        WindowGroup {
            Root(roster: roster, push: push)
                .environment(push)
                .task { if roster.phase != .loaded { await roster.load() } }
        }
    }
}

/// Setup until a gateway is known, then the bots.
struct Root: View {
    let roster: RosterModel
    let push: PushModel
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    /// On an iPad another app's window can be the one in use, with ours active all the while.
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let theme = Theme(scheme)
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
        .background(theme.canvas.ignoresSafeArea())
        .tint(theme.text)
        .preferredColorScheme(appearance.scheme)
        .onChange(of: scenePhase == .active && appearsActive, initial: true) { _, isInFront in
            if isInFront { roster.cameToFront() }
        }
        // Notifications follow the gateway: registered again each time it is connected, as
        // what they need may have changed, and turned off when it is left.
        .onChange(of: roster.phase, initial: true) {
            switch roster.phase {
            case .loaded: Task { await push.connected() }
            case .needsSetup:
                push.disconnected()
                PhoneNotifications.shared.tapped = nil
            default: break
            }
        }
        .onChange(of: scenePhase, initial: true) {
            guard scenePhase == .active else { return }
            Task { await push.opened() }
        }
    }
}
