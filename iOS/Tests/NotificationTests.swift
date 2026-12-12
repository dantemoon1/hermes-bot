import Foundation
import HermesKit
import Testing
import UserNotifications

/// What opens a notification, with this simulator's own Keychain. `xcrun simctl push` shows
/// what it is given without asking the extension, so the extension is asked here.
@MainActor
@Suite(.serialized)
struct NotificationTests {
    /// The first of the plugin's own vectors (`Push/tests/fixtures/sealed.json`).
    private let sealed = "ZGVmZ2hpamtsbW5vMzmoREPYerxKCyuEv0dQ3xawb3r4Tt9Qxb7IMdmZhxz8jGD5diarJJSAWFyVJ6u/fim0x0I/NQiThYy6ju/B+SjtvXqzORtx4wrNLmT5VJMJWGxc0rH+6P3dFLAUMXRz7B7mRB8/0Q7A2KN86bc2z7qawChbF2jRBkyC"
    private let pairing = PushPairing(
        relay: URL(string: "https://relay.example.com")!, installKey: String(repeating: "0123456789abcdef", count: 4), previewKey: Data(0..<32))!

    /// The extension as it was built into the app.
    private func builtIn() throws -> [String: Any] {
        let folder = try #require(Bundle.main.builtInPlugInsURL)
        let info = folder.appending(path: "HermesBotNotifications.appex/Info.plist")
        return try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any])
    }

    private func shown(_ userInfo: [AnyHashable: Any]) async -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Hermes Bot"
        content.body = "New message"
        content.userInfo = userInfo
        let request = UNNotificationRequest(identifier: "a", content: content, trigger: nil)
        return await withCheckedContinuation { shown in
            NotificationService().didReceive(request) { content in
                nonisolated(unsafe) let content = content
                shown.resume(returning: content)
            }
        }
    }

    @Test func theExtensionIsBuiltInAndLooksWhereTheAppKeepsTheKeys() throws {
        let info = try builtIn()
        let declared = try #require(info["NSExtension"] as? [String: Any])
        #expect(declared["NSExtensionPointIdentifier"] as? String == "com.apple.usernotifications.service")
        #expect(declared["NSExtensionPrincipalClass"] as? String == "HermesBotNotifications.NotificationService")
        let group = try #require(Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String)
        #expect(info["PushKeychainGroup"] as? String == group)
        #expect(group.hasSuffix(".com.dantemoon1.hermes-bot.ios.notifications"))
    }

    @Test func aNotificationIsShownInItsOwnWords() async throws {
        let group = try #require(Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String)
        let store = PushKeychain(group: group)
        let before = store.registration
        defer { try? store.keep(before) }
        try store.keep(PushRegistration(pairing: pairing, gateway: "g", token: "aa"))
        let opened = await shown(["sealed": sealed, "install_hash": pairing.installHash])
        #expect(opened.title == "Trips")
        #expect(opened.body == "The 9:40 is cheaper, but it lands after the museum shuts.")
        // What cannot be opened is shown as it came, and so is all of it once turned off.
        #expect(await shown(["sealed": sealed, "install_hash": "0"]).title == "Hermes Bot")
        try store.keep(nil)
        let closed = await shown(["sealed": sealed, "install_hash": pairing.installHash])
        #expect(closed.title == "Hermes Bot")
        #expect(closed.body == "New message")
    }

    /// The gateway's token is not in what the extension can see.
    @Test func theKeysAreInAGroupOfTheirOwn() throws {
        let group = try #require(Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String)
        let store = PushKeychain(service: "HermesBot notifications test", group: group)
        defer { try? store.keep(nil) }
        try store.keep(PushRegistration(pairing: pairing, gateway: "g", token: "aa"))
        #expect(store.registration?.pairing == pairing)
        let app = group.replacingOccurrences(of: ".notifications", with: "")
        #expect(PushKeychain(service: "HermesBot notifications test", group: app).registration == nil)
    }
}
