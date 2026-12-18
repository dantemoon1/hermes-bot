import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UserNotifications

/// The phone's side of notifications: registering with Apple, what is shown while the app is
/// in front, and the chat a tap leads to.
@MainActor @Observable
final class PhoneNotifications: NSObject {
    static let shared = PhoneNotifications()

    /// The chat of a notification tapped, until it has been opened.
    var tapped: PushTarget?
    var catchUpRequested: ContinuousClock.Instant?
    /// Kept after navigation until the chat can match the live question or card, or another tap takes its place.
    struct PendingDecision: Equatable, Sendable {
        enum Destination: Equatable, Sendable {
            case decision(String)
            case card(String)
            /// Catch Up tap on a bot whose history needs a fresh read: resolves the newest
            /// settled card newer than the pre-open read mark once `chat.shows > afterShow`.
            case latestSettledCard(since: Date?, afterShow: Int)
        }

        let target: PushTarget
        let destination: Destination

        var request: String? {
            if case .decision(let id) = destination { return id }
            return nil
        }

        var card: String? {
            if case .card(let ref) = destination { return ref }
            return nil
        }

        var isLatestSettledCard: Bool {
            if case .latestSettledCard = destination { return true }
            return false
        }

        var needsCardResolution: Bool {
            switch destination {
            case .card, .latestSettledCard: true
            case .decision: false
            }
        }

        init(target: PushTarget, request: String) {
            self.target = target
            self.destination = .decision(request)
        }

        init(target: PushTarget, card: String) {
            self.target = target
            self.destination = .card(card)
        }

        init(target: PushTarget, latestSettledCardSince mark: Date?, afterShow: Int) {
            self.target = target
            self.destination = .latestSettledCard(since: mark, afterShow: afterShow)
        }
    }
    var pendingDecision: PendingDecision?

    func receiveTap(_ words: PushWords) {
        guard let target = words.target else { return }
        catchUpRequested = nil
        ShareBridge.shared.cancelShortcut()
        if let request = words.request {
            pendingDecision = PendingDecision(target: target, request: request)
        } else if let card = words.card {
            pendingDecision = PendingDecision(target: target, card: card)
        } else {
            pendingDecision = nil
        }
        tapped = target
    }

    /// The chat in front of the person, whose notifications are not shown, and go.
    var showing: PushTarget? {
        didSet { if let showing, showing != oldValue { clear(showing) } }
    }

    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<String, any Error>] = [:]

    /// Where the keys are, for the app and its notification extension alike.
    nonisolated static var store: PushKeychain {
        #if DEBUG && targetEnvironment(simulator)
        if (1024...65535).contains(UserDefaults.standard.integer(forKey: "pretendPort")) {
            return PushKeychain(service: "Hermie pretend notifications", group: nil)
        }
        #endif
        return PushKeychain(group: Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String)
    }

    /// What the app's model of notifications asks of the phone.
    var phone: PushModel.Phone {
        PushModel.Phone(
            permission: {
                switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
                case .notDetermined: .notAsked
                case .denied: .denied
                default: .allowed
                }
            },
            askPermission: { (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false },
            token: { try await self.token() },
            forgetToken: { UIApplication.shared.unregisterForRemoteNotifications() },
            app: Bundle.main.bundleIdentifier ?? "", isSandbox: Self.isSandbox)
    }

    /// Where a gateway gets the plugin. A debug build can be told by launch arguments.
    static var plugin: PushModel.Plugin? {
        let info = Bundle.main.infoDictionary ?? [:]
        var address = info["PushPlugin"] as? String, reference = info["PushPluginReference"] as? String
        var version = info["PushPluginVersion"] as? String
        #if DEBUG
        address = UserDefaults.standard.string(forKey: "pushPlugin") ?? address
        reference = UserDefaults.standard.string(forKey: "pushPluginReference") ?? reference
        version = UserDefaults.standard.string(forKey: "pushPluginVersion") ?? version
        #endif
        return PushModel.Plugin(address: address, reference: reference, version: version)
    }

    /// A copy put on the phone from Xcode is notified by Apple's sandbox, and one from
    /// TestFlight or the App Store is not: which, it says in the profile it came with, which
    /// the App Store's has none of.
    private static let isSandbox: Bool = {
        #if targetEnvironment(simulator)
        return true
        #else
        guard let file = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let data = try? Data(contentsOf: file),
              let start = data.range(of: Data("<plist".utf8)), let end = data.range(of: Data("</plist>".utf8)),
              let profile = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return false }
        return (profile["Entitlements"] as? [String: Any])?["aps-environment"] as? String == "development"
        #endif
    }()

    // MARK: Apple

    /// What Apple calls this phone. Apple may never answer, as when the phone is offline.
    private func token() async throws -> String {
        #if targetEnvironment(simulator)
        // Apple never answers a simulator signed by no one, and `xcrun simctl push`, which
        // notifies one, needs no name of Apple's.
        return String(repeating: "5e", count: 32)
        #else
        let id = UUID()
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            waiting.removeValue(forKey: id)?.resume(throwing: URLError(.timedOut))
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation {
            waiting[id] = $0
            UIApplication.shared.registerForRemoteNotifications()
        }
        #endif
    }

    fileprivate func answer(_ token: Result<String, any Error>) {
        let all = waiting.values
        waiting = [:]
        for one in all { one.resume(with: token) }
    }

    // MARK: What has come

    /// Whether a notification about `target` is about the chat shown.
    nonisolated private static func isSame(_ target: PushTarget, _ shown: PushTarget) -> Bool {
        if case .chat(let id, let root) = shown { return target.isChat(id, root: root) }
        return target == shown
    }

    /// Takes a chat's notifications away once it is in front.
    private func clear(_ shown: PushTarget) {
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let its = delivered.filter { notification in
                Self.target(of: notification).map { Self.isSame($0, shown) } ?? false
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: its.map(\.request.identifier))
        }
    }
}

/// Hears from iOS what only an app's delegate hears.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Before the launch is over, so the tap that launched the app is heard.
        UNUserNotificationCenter.current().delegate = PhoneNotifications.shared
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        PhoneNotifications.shared.answer(.success(token.map { String(format: "%02x", $0) }.joined()))
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        PhoneNotifications.shared.answer(.failure(error))
    }
}

// With completion handlers, since iOS ends the app if it is answered away from the main thread,
// which is where the `async` forms of these answer from.
extension PhoneNotifications: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let target = Self.target(of: notification)
        nonisolated(unsafe) let done = done
        DispatchQueue.main.async {
            let isShowing = self.showing.flatMap { shown in target.map { Self.isSame($0, shown) } } ?? false
            done(isShowing ? [] : [.banner, .list, .sound])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void
    ) {
        let words = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? PushWords(in: response.notification.request.content.userInfo, from: Self.store) : nil
        nonisolated(unsafe) let done = done
        DispatchQueue.main.async {
            if let words { self.receiveTap(words) }
            done()
        }
    }

    nonisolated private static func target(of notification: UNNotification) -> PushTarget? {
        PushWords(in: notification.request.content.userInfo, from: store)?.target
    }
}

/// Notifications in Settings: a switch, and what it is doing or why it is off.
struct NotificationsSection: View {
    let roster: RosterModel
    @Environment(PushModel.self) private var push
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL

    var body: some View {
        if push.isOffered {
            Section {
                Toggle("Notifications", isOn: Binding(
                    get: { push.isOn },
                    set: { on in if on { Task { await push.turnOn() } } else { push.turnOff() } }
                ))
                .tint(.green)
                .disabled(push.isBusy || roster.phase != .loaded)
                // A newer plugin waits on the gateway for Hermes to restart, which interrupts
                // any bot at work: so only when asked, and with nothing more asked here.
                if push.restartWaits, push.isOn {
                    let isDisabled = push.isBusy || roster.phase != .loaded
                    Button("Restart Hermes") { Task { await push.restartForUpdate() } }
                        .foregroundStyle(isDisabled ? Theme(scheme).secondaryText : Theme(scheme).text)
                        .disabled(isDisabled)
                }
                if push.isDenied {
                    Button("Open iOS Settings") {
                        if let settings = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(settings) }
                    }
                    .foregroundStyle(Theme(scheme).text)
                }
            } footer: {
                Text(Self.note(on: push, device: Device.name, gateway: roster.gatewayName))
            }
        }
    }

    static func note(on push: PushModel, device: String, gateway name: String?) -> String {
        let gateway = name ?? "this gateway"
        let off = "Notifies this \(device) when a bot replies or needs you."
        switch push.step {
        case .permission: return "Waiting for permission…"
        case .installing: return "Installing on \(gateway)…"
        case .restarting: return "Restarting \(gateway)… You can close Settings while this finishes."
        case .registering: return "Registering this \(device)…"
        case .looking: return off
        case nil: break
        }
        if push.isDenied { return "Notifications are off for Hermie in iOS Settings." }
        switch push.problem {
        case .notPossible: return "Couldn't set up notifications on \(gateway). Update Hermes or allow plugins there."
        case .noRelay: return "\(name ?? "This gateway") has no notification service set."
        case .refused: return "Couldn't register this \(device) with the notification service."
        case .notInstalled: return "Couldn't install notifications on \(gateway). Try again."
        case .didNotComeBack: return "\(name ?? "This gateway") didn't come back after restarting. Check Hermes and try again."
        case .notReached: return "Couldn't reach the notification service. Check your connection and try again."
        case nil:
            if push.restartWaits, push.isOn { return "A notification update is ready on \(gateway). Restarting finishes it and interrupts any bot at work." }
            return push.isOn ? "On for this \(device) on \(gateway)." : off
        }
    }
}

extension View {
    /// Asks once, for each update of the plugin that waits for Hermes to restart, whether to
    /// restart it now (`asks`), and says so if a restart asked for there then went wrong
    /// (`tells`). Both only on the lists or a chat with nothing of ours over them, which the
    /// lists decide (`RosterScreen.pushAsks`, `pushTells`), and both count as over them.
    func asksToRestartForNotifications(on roster: RosterModel, push: PushModel?, asks: Bool, tells: Bool) -> some View {
        alert("Restart Hermes?", isPresented: Binding(get: { asks }, set: { if !$0 { push?.noteAsked() } })) {
            Button("Not Now", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("Restart") { Task { await push?.restartForUpdate(fromAlert: true) } }
        } message: {
            Text("A notification update is ready on \(roster.gatewayName ?? "this gateway"). Notifications keep working until you restart, which interrupts any bot at work.")
        }
        .alert(RestartFailed.title, isPresented: Binding(get: { tells }, set: { if !$0 { push?.noteRestartFailureSeen() } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(RestartFailed.message(for: push?.restartFailed, gateway: roster.gatewayName))
        }
    }

    /// Asks before the plugin is put on the gateway, since that may interrupt a bot at work.
    func asksToInstallNotifications(on roster: RosterModel, push: PushModel) -> some View {
        alert("Set up notifications?", isPresented: Binding(get: { push.asksToInstall }, set: { push.asksToInstall = $0 })) {
            Button("Cancel", role: .cancel) {}
            Button("Install") { Task { await push.install() } }
        } message: {
            Text("This installs a small plugin on \(roster.gatewayName ?? "this gateway") and may restart Hermes, interrupting any bot at work.")
        }
    }
}

/// What is said when a restart asked for in the alert went wrong (Neon's words). Only OK: trying
/// again at once would interrupt the bots again, and is in Settings where a restart is still owed.
@MainActor enum RestartFailed {
    static let title = "Notification update didn't finish"

    static func message(for problem: PushModel.Problem?, gateway name: String?) -> String {
        switch problem {
        case .notReached: "Couldn't reach the notification service. Check your connection."
        case .refused: "Couldn't register this \(Device.name) with the notification service. Notifications are off."
        default: "\(name ?? "This gateway") didn't come back after restarting. Check Hermes, then try again in Settings."
        }
    }
}
