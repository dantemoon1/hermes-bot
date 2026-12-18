import Foundation
import Testing
@testable import HermesKit

@Suite(.serialized, .timeLimit(.minutes(2)))
struct RegularChatTests {
    /// Launches `Tools/fake-gateway.py` on an ephemeral port for isolated HermesKit integration tests.
    final class PretendGateway {
        let process = Process()
        let address: String
        let port: Int

        init(mode: String = "interrupt", walletPython: String? = nil) async throws {
            let script = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Tools/fake-gateway.py")
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [walletPython ?? "python3", script.path, "0", mode]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let portFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("hermeskit-pretend-\(UUID().uuidString)")
            var env = ProcessInfo.processInfo.environment
            env["HERMIE_WALLET"] = walletPython == nil ? nil : "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            env["HERMES_PRETEND_PORT_FILE"] = portFile.path
            process.environment = env
            try process.run()
            defer { try? FileManager.default.removeItem(at: portFile) }

            var bound: Int?
            for _ in 0..<100 {
                if let written = try? String(contentsOf: portFile, encoding: .utf8),
                   let parsed = Int(written.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    bound = parsed
                    break
                }
                if !process.isRunning { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let bound else {
                process.terminate()
                process.waitUntilExit()
                throw StartupError("fake-gateway.py failed to report a bound port")
            }
            self.port = bound
            self.address = "127.0.0.1:\(bound)"

            let status = URL(string: "http://\(address)/api/status")!
            for _ in 0..<100 {
                if (try? await URLSession.shared.data(from: status)) != nil { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            process.terminate()
            process.waitUntilExit()
            throw StartupError("fake-gateway.py did not answer /api/status on port \(bound)")
        }

        func connectedClient() async throws -> GatewayClient {
            let endpoint = try #require(GatewayEndpoint(address))
            let client = GatewayClient(endpoint: endpoint, token: "demo")
            await client.connect()
            return client
        }

        struct StartupError: Error, CustomStringConvertible {
            let description: String
            init(_ description: String) { self.description = description }
        }

        deinit { process.terminate() }
    }

    @Test func listRegularChatsExcludesInternalSourcesAndOrdersPinnedFirst() async throws {
        let gw = try await PretendGateway()
        let client = try await gw.connectedClient()
        let listed = try await client.listRegularChats()

        #expect(listed.map(\.id) == ["reg-pinned", "reg-today", "reg-yesterday", "reg-older"])
        #expect(listed.first?.isPinned == true)
        #expect(!listed.contains { ["reg-cron", "reg-telegram", "reg-archived", "reg-hidden", "reg-empty"].contains($0.id) })
        await client.disconnect()
    }

    @Test func searchRegularChatsFindsTranscriptHitsAndStripsMarkTags() async throws {
        let gw = try await PretendGateway()
        let client = try await gw.connectedClient()

        let hits = try await client.searchRegularChats(query: "notarization")
        #expect(hits.map(\.id) == ["reg-today"])
        let hit = try #require(hits.first)
        #expect(hit.title == "Release checklist")
        #expect(hit.snippet.contains("notarization"))
        // The marks Hermes puts round what was found are taken out.
        #expect(!hit.snippet.contains(">>>"))
        #expect(!hit.snippet.contains("<<<"))

        // Internal and hidden sessions never leak into search results. Real Hermes searches
        // archived chats too and says so: those are left out here.
        #expect(try await client.searchRegularChats(query: "cron summary").isEmpty)
        #expect(try await client.searchRegularChats(query: "Archived").isEmpty)
        #expect(try await client.searchRegularChats(query: "canonical hidden").isEmpty)

        // Hermes's marks and written-out escapes collapse into readable text; nothing else
        // that merely looks like markup is touched.
        #expect(ChatSearchResult.stripTags("reading >>>weather<<< report\\n64°") == "reading weather report 64°")
        #expect(ChatSearchResult.stripTags("use <b>bold</b> and <mark>this</mark>") == "use <b>bold</b> and <mark>this</mark>")
        #expect(ChatSearchResult.stripTags("one\ntwo   three") == "one two three")
        await client.disconnect()
    }

    @Test func aChatMadeTwiceWithOneKeyIsOneChat() async throws {
        let gw = try await PretendGateway()
        let client = try await gw.connectedClient()
        let first = try await client.startRegularChat(creationKey: "draft-1")
        let again = try await client.startRegularChat(creationKey: "draft-1")
        let other = try await client.startRegularChat(creationKey: "draft-2")
        #expect(first.storedID != nil)
        #expect(first.storedID == again.storedID)
        #expect(first.storedID != other.storedID)
        await client.disconnect()
    }

    @Test func aChatCanBeAskedAboutByItsID() async throws {
        let gw = try await PretendGateway()
        let client = try await gw.connectedClient()
        #expect(try await client.regularChatExists("reg-older") == true)
        try await client.deleteRegularChat("reg-older")
        #expect(try await client.regularChatExists("reg-older") == false)
        await client.disconnect()
    }

    @Test func aChatIsNotedAsReadOnlyWhileItIsStillShown() async throws {
        let gw = try await PretendGateway()
        let client = try await gw.connectedClient()
        func unread() async throws -> Bool {
            try #require(try await client.listRegularChats(profile: "default", limit: 80, offset: 0).first { $0.id == "reg-today" }).isUnread
        }
        #expect(try await unread())
        // More was said than is on screen: nothing is written.
        #expect(try await client.markRegularChatRead("reg-today") { false } == false)
        #expect(try await unread())
        #expect(try await client.markRegularChatRead("reg-today") { true })
        #expect(try await unread() == false)
        // A chat already deleted is deleted: asked again, it is no failure.
        try await client.deleteRegularChat("reg-older")
        try await client.deleteRegularChat("reg-older")
        await client.disconnect()
    }

    @Test func startRegularChatCreatesRegularSessionWithoutDisturbingDefaultBot() async throws {
        let gw = try await PretendGateway()
        let client = try await gw.connectedClient()

        let botsBefore = try await client.listBots()
        let defaultBefore = try #require(botsBefore.first { $0.isDefault })

        let created = try await client.startRegularChat(
            profile: "default",
            model: ModelChoice(provider: "northwind", model: "orbit-pro"),
            reasoning: .high
        )
        let storedID = try #require(created.storedID)
        #expect(storedID != defaultBefore.chat?.id)
        #expect(try await client.sessionReasoning(in: created, profile: "default") == .high)

        let botsAfter = try await client.listBots()
        let defaultAfter = try #require(botsAfter.first { $0.isDefault })
        #expect(defaultAfter.chat?.id == defaultBefore.chat?.id)
        #expect(defaultAfter.model == defaultBefore.model)
        #expect(try await client.reasoning(ofBot: "default") == .medium)
        await client.disconnect()
    }

    @Test func updateAndDeleteRegularChatPersistViaFencedHTTP() async throws {
        let gw = try await PretendGateway()
        let client = try await gw.connectedClient()

        try await client.updateRegularChat("reg-today", title: "Release 0.3", pinned: true, unread: false)
        let updated = try await client.listRegularChats()
        let today = try #require(updated.first { $0.id == "reg-today" })
        #expect(today.title == "Release 0.3")
        #expect(today.isPinned)
        #expect(!today.isUnread)

        try await client.updateRegularChat("reg-older", archived: true)
        let afterArchive = try await client.listRegularChats()
        #expect(!afterArchive.contains { $0.id == "reg-older" })

        try await client.deleteRegularChat("reg-yesterday")
        let afterDelete = try await client.listRegularChats()
        #expect(!afterDelete.contains { $0.id == "reg-yesterday" })

        await #expect(throws: GatewayError.self) {
            try await client.updateRegularChat("reg-yesterday", title: "Gone")
        }
        await client.disconnect()
    }

    @Test(arguments: ["interrupt", "authority"])
    func branchRegularChatWorksInDefaultAndAuthorityModes(mode: String) async throws {
        let gw = try await PretendGateway(mode: mode)
        let client = try await gw.connectedClient()

        let branched = try await client.branchRegularChat("reg-today", profile: "default")
        let branchID = branched.storedID ?? branched.sessionID
        #expect(branchID != "reg-today")

        let messages = try await client.chatMessages(sessionID: branchID, profile: "default")
        #expect(messages.count == 2)
        #expect(messages.last?.text.contains("notarization") == true)

        let listed = try await client.listRegularChats()
        let match = try #require(listed.first { $0.id == branchID })
        #expect(match.lineageRootID == "reg-today")
        await client.disconnect()
    }

    @Test(arguments: ["interrupt", "authority"])
    func perChatModelAndReasoningLeaveDefaultBotUnchanged(mode: String) async throws {
        let gw = try await PretendGateway(mode: mode)
        let client = try await gw.connectedClient()

        let live = try await client.openChat(BotChat(id: "reg-today"), profile: "default")
        let firstOutcome = try await client.setSessionModel(
            ModelChoice(provider: "northwind", model: "orbit-max"),
            in: live,
            profile: "default"
        )
        guard case .needsConfirming(let msg, let token) = firstOutcome else {
            Issue.record("Expected confirmation prompt before switching session to orbit-max")
            await client.disconnect()
            return
        }
        #expect(!msg.isEmpty)
        if mode == "authority" { #expect(token != nil) }

        let confirmed = try await client.setSessionModel(
            ModelChoice(provider: "northwind", model: "orbit-max"),
            in: live,
            profile: "default",
            confirmed: true,
            confirmToken: token
        )
        #expect(confirmed == .saved)

        try await client.setSessionReasoning(.xhigh, in: live, profile: "default")
        #expect(try await client.sessionReasoning(in: live, profile: "default") == .xhigh)

        // Default bot profile stays untouched.
        let defaultBot = try #require(try await client.listBots().first { $0.isDefault })
        #expect(defaultBot.model == "orbit-mini")
        if mode == "authority" {
            let mainLive = try await client.openChat(try #require(defaultBot.chat), profile: "default")
            #expect(try await client.sessionReasoning(in: mainLive, profile: "default") == .medium)
        } else {
            #expect(try await client.reasoning(ofBot: "default") == .medium)
        }
        await client.disconnect()
    }

    @Test func noSessionsGatewayReportsUnsupported() async throws {
        let gw = try await PretendGateway(mode: "no-sessions")
        let client = try await gw.connectedClient()

        // Bots remain readable even when regular sessions endpoints are absent.
        #expect(!(try await client.listBots()).isEmpty)

        await #expect(throws: GatewayError.unsupported(method: "sessions.list")) {
            try await client.listRegularChats()
        }
        await #expect(throws: GatewayError.unsupported(method: "sessions.search")) {
            try await client.searchRegularChats(query: "checklist")
        }
        await #expect(throws: GatewayError.unsupported(method: "session.create")) {
            try await client.startRegularChat()
        }
        await #expect(throws: GatewayError.unsupported(method: "sessions.update")) {
            try await client.updateRegularChat("reg-today", title: "Renamed")
        }
        await #expect(throws: GatewayError.unsupported(method: "sessions.delete")) {
            try await client.deleteRegularChat("reg-today")
        }
        await #expect(throws: GatewayError.unsupported(method: "session.branch_stored")) {
            try await client.branchRegularChat("reg-today")
        }
        await client.disconnect()
    }
}
