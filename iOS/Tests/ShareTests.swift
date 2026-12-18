import Foundation
import HermesBotCore
import HermesKit
import Intents
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Hermes_Bot

@Suite(.serialized)
@MainActor
struct ShareTests {
    private let bot = ShareRecipient(id: "default", name: "Hermie", faces: [.main])

    private func isolated() throws -> ShareBox {
        let shared = try #require(ShareBox.shared)
        let account = UUID().uuidString
        return ShareBox(root: FileManager.default.temporaryDirectory.appending(path: account),
                        keychainGroup: shared.keychainGroup, keychainAccount: account)
    }

    @Test func shareAppearsInTheSystemPickerAndOnlyHasItsOwnKeychainGroup() throws {
        let plugins = try #require(Bundle.main.builtInPlugInsURL)
        let url = plugins.appending(path: "HermieShare.appex/Info.plist")
        let info = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        let ext = try #require(info["NSExtension"] as? [String: Any])
        #expect(ext["NSExtensionPointIdentifier"] as? String == "com.apple.share-services")
        #expect(ext["NSExtensionPrincipalClass"] as? String == "HermieShare.ShareViewController")
        let attributes = try #require(ext["NSExtensionAttributes"] as? [String: Any])
        #expect(attributes["IntentsSupported"] as? [String] == ["INSendMessageIntent"])
        let activities = Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String]
        #expect(activities?.contains("INSendMessageIntent") == true)
        let group = try #require(ShareBox.shared?.keychainGroup)
        #expect(info["ShareKeychainGroup"] as? String == group)
        #expect(group.hasSuffix(".ios.share"))
        #expect(info["PushKeychainGroup"] == nil && info["GatewayKeychainGroup"] == nil)
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil)
    }

    @Test func tappingABotPreselectsOnlyThatConversation() async throws {
        let box = try isolated()
        defer { box.forget() }
        let endpoint = try #require(GatewayEndpoint("https://example.org"))
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        let access = try #require(await client.shareAccess())
        let trips = ShareRecipient(id: "private-profile", name: "Trips", faces: [.init(seed: "trips")])
        let group = ShareRecipient(id: "group:trip", name: "Weekend", faces: [])
        let list = try box.publish(access, recipients: [bot, trips, group], picturePending: false)
        #expect(BotSuggestion.interaction(for: group, in: list) == nil)
        let activity = try #require(BotSuggestion.interaction(for: trips, in: list))
        #expect(activity.direction == .outgoing)
        let intent = try #require(activity.intent as? INSendMessageIntent)
        let id = try #require(intent.conversationIdentifier)
        #expect(UUID(uuidString: id) != nil && activity.groupIdentifier == id)
        #expect(intent.content == nil && intent.sender == nil && intent.attachments?.isEmpty != false)
        let person = try #require(intent.recipients?.first)
        #expect(person.displayName == trips.name && person.image != nil)
        #expect(person.personHandle?.value == id && person.contactIdentifier == nil)
        #expect(BotSuggestion.portrait(trips)?.cgImage?.width == 360)

        let launch = ShareLaunch(intent: intent)
        #expect(launch.initialRecipient(in: list, recent: bot) == trips)
        #expect(ShareLaunch(intent: nil).initialRecipient(in: list, recent: bot) == bot)
        #expect(ShareLaunch.suggestion(nil).initialRecipient(in: list, recent: bot) == nil)
        let renamed = ShareRecipient(id: trips.id, name: "Flights", faces: [.main])
        let updated = try box.publish(access, recipients: [bot, renamed], picturePending: false)
        #expect(launch.initialRecipient(in: updated, recent: bot) == renamed)
        let deleting = try box.publish(access, recipients: [bot], picturePending: false, pendingDeletion: [trips.id])
        #expect(deleting.resolveControl(id) == nil)
        #expect(launch.initialRecipient(in: deleting, recent: bot) == nil)
        let failed = try box.publish(access, recipients: [bot, renamed], picturePending: false)
        #expect(failed.resolveControl(id) == renamed)
        #expect(launch.initialRecipient(in: failed, recent: bot) == renamed)
        _ = try box.publish(access, recipients: [bot], picturePending: false)
        let replacement = try box.publish(access, recipients: [bot, trips], picturePending: false)
        #expect(launch.initialRecipient(in: replacement, recent: bot) == nil)
        do {
            _ = try await box.deliver(to: trips, scope: list.scope, text: "Check", urls: [],
                                      conversation: try #require(list.conversations?[trips.id]))
            Issue.record("An old selection reached a recreated bot")
        } catch let error as CocoaError { #expect(error.code == .userCancelled) }
        let other = GatewayClient(endpoint: endpoint, token: "changed")
        let next = try #require(await other.shareAccess())
        let switched = try box.publish(next, recipients: [bot, trips], picturePending: false)
        #expect(launch.initialRecipient(in: switched, recent: bot) == nil)
        #expect(replacement.conversations?[trips.id] != switched.conversations?[trips.id])
    }

    @Test func selectedTextAndLinksStayTogetherAndPrivateURLsStayOut() async throws {
        let item = NSExtensionItem()
        let link = try #require(URL(string: "https://example.org/hotels"))
        item.attachments = [NSItemProvider(object: link as NSURL)]
        let input = try await ShareInput.load([item], into: FileManager.default.temporaryDirectory)
        #expect(input.link == link)
        #expect(input.message("  Compare these  ") == "Compare these\n\nhttps://example.org/hotels")
        item.attachments = [NSItemProvider(object: "The desk closes at nine" as NSString)]
        let selected = try await ShareInput.load([item], into: FileManager.default.temporaryDirectory)
        #expect(selected.message("") == "The desk closes at nine")
        item.attachments = [NSItemProvider(object: "Read @file:notes and ask @trips" as NSString)]
        let external = try await ShareInput.load([item], into: FileManager.default.temporaryDirectory)
        #expect(external.message("") == "Read ＠file:notes and ask @trips")
        item.attachments = [NSItemProvider(object: NSURL(string: "https://user:password@example.org")!)]
        do {
            _ = try await ShareInput.load([item], into: FileManager.default.temporaryDirectory)
            Issue.record("URL with credentials was accepted")
        } catch ShareInput.Problem.unsupported {}
    }

    @Test func pdfFromFilesUsesTheProvidersTemporaryLease() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try ShareBox.prepare(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Hotel.pdf")
        let pdf = Data("%PDF-1.4\n%%EOF".utf8)
        try pdf.write(to: source)
        let item = NSExtensionItem()
        let provider = NSItemProvider()
        provider.suggestedName = "Hotel.pdf"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { done in
            done(source, false, nil)
            return nil
        }
        item.attachments = [provider]
        let input = try await ShareInput.load([item], into: folder.appending(path: "intake"))
        try FileManager.default.removeItem(at: source)
        let copy = try #require(input.files.first)
        #expect(copy.url.lastPathComponent == "Hotel.pdf")
        #expect(try Data(contentsOf: copy.url) == pdf)
    }

    @Test(arguments: [false, true])
    func fileAndDraftSurviveProviderCleanupAndInterruptedSubmission(confirmedLater: Bool) async throws {
        let box = try isolated()
        defer { box.forget() }
        let endpoint = try #require(GatewayEndpoint("https://example.org"))
        let connection = GatewayClient(endpoint: endpoint, token: "demo")
        let access = try #require(await connection.shareAccess())
        let list = try box.publish(access, recipients: [bot], picturePending: true)
        let provider = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let data = Data("%PDF-1.4".utf8)
        try data.write(to: provider)
        let imported = try ShareInput.importFile(provider, type: .pdf, name: "../Itinerary.pdf",
                                                 into: box.root.appending(path: "staging"))
        try FileManager.default.removeItem(at: provider)
        #expect(imported.url.lastPathComponent == "Itinerary.pdf")
        // A pending legacy picture prevents even opening a connection.
        let result = try await box.deliver(to: bot, scope: list.scope, text: "Compare", urls: [imported.url])
        #expect(result == .unsent)
        try FileManager.default.removeItem(at: imported.url)
        let saved = try #require(box.pending(in: list.scope).first)
        #expect(!saved.uncertain)
        #expect(try Data(contentsOf: box.files(saved)[0]) == data)
        let renamed = ShareRecipient(id: bot.id, name: "Garden", faces: [])
        _ = try box.publish(access, recipients: [renamed], picturePending: false)
        var lease: FileHandle? = try box.reserve(saved)
        #expect(box.pending(in: list.scope).isEmpty)
        #expect(throws: CocoaError.self) { try box.reserve(saved) }
        try lease?.close()
        lease = nil
        #expect(box.pending(in: list.scope) == [saved])
        try box.markSubmitting(saved, inApp: true)
        #expect(box.pending(in: list.scope).first?.uncertain == true)
        box.finishReview(saved, accepted: false)
        #expect(box.pending(in: list.scope) == [saved])
        try box.markSubmitting(saved)
        #expect(box.pending(in: list.scope).first?.uncertain == true)
        let uncertain = try #require(box.pending(in: list.scope).first)
        #expect(throws: CocoaError.self) { try box.reserve(saved) }
        let retry = try box.reserve(uncertain)
        box.finishReview(uncertain, accepted: confirmedLater)
        try retry.close()
        #expect(box.pending(in: list.scope) == (confirmedLater ? [] : [uncertain]))
        #expect(FileManager.default.fileExists(atPath: box.files(saved)[0].path) == !confirmedLater)
        let replacement = GatewayClient(endpoint: endpoint, token: "other")
        let nextAccess = try #require(await replacement.shareAccess())
        let other = try box.publish(nextAccess, recipients: [bot], picturePending: false)
        #expect(other.scope != list.scope)
        #expect(HermieRecipient(bot, scope: list.scope).id != HermieRecipient(bot, scope: other.scope).id)
        #expect(box.pending(in: other.scope).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: box.files(saved)[0].path))
        #expect(throws: CocoaError.self) { try box.markSubmitting(saved) }
    }

    @Test func differentAccountsCannotReuseARecipientOrDraft() async throws {
        let endpoint = try #require(GatewayEndpoint("https://example.org"))
        func signed(_ user: String, _ provider: String, _ token: String) async throws -> GatewayClient.ShareAccess {
            let signed = SignedIn(accessToken: token, refreshToken: "never-copy-this", expiresAt: Date().addingTimeInterval(3600),
                                  provider: provider, userID: user)
            let client = GatewayClient(endpoint: endpoint, credential: .signedIn(SignedInSession(signed, at: endpoint)))
            return try #require(await client.shareAccess())
        }
        let first = try await signed("person", "basic", "one")
        let renewed = try await signed("person", "basic", "two")
        let another = try await signed("person", "other", "two")
        let unnamed = try await signed("", "basic", "one")
        let unknown = try await signed("", "basic", "two")
        #expect(first.sameAccount(as: renewed))
        #expect(!first.sameAccount(as: another))
        #expect(!unnamed.sameAccount(as: unknown))
        #expect(!String(decoding: try JSONEncoder().encode(first), as: UTF8.self).contains("never-copy-this"))
    }
}
