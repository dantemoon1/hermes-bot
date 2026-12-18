import Foundation
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor @Suite(.timeLimit(.minutes(1)))
struct DeviceOperationTests {
    private final class Store: DeviceSourceStore {
        typealias Source = DeviceConnections.Source
        typealias Permission = DeviceConnections.Permission
        var os: [Source: Permission] = [:]
        var grant = Permission.allowed
        var prompts = 0, reads = 0, adds = 0, undos = 0
        var duringRequest: (() -> Void)?
        var duringRead: (() -> Void)?
        func permission(_ source: Source) -> Permission { os[source] ?? .unknown }
        func request(_ source: Source) async {
            prompts += 1
            os[source] = grant
            duringRequest?()
        }
        func perform(_ action: DeviceAction, valid: @escaping @MainActor () -> Bool) async -> DeviceOutcome {
            duringRead?()
            guard valid() else { return .unavailable }
            if action.isRead {
                reads += 1
                return .answer("private result")
            }
            adds += 1
            return .added(list: "personal list", token: "opaque")
        }
        func undo(_ token: String, valid: @escaping @MainActor () -> Bool) async -> Bool {
            guard valid(), token == "opaque" else { return false }
            undos += 1
            return true
        }
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let store = Store()
    private func start(_ gateway: Pretend) async throws -> RosterModel {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        await roster.startDeviceSources(store, folder: folder, invite: true)
        try #require(roster.deviceConnections != nil)
        return roster
    }

    private func ask(_ roster: RosterModel, _ words: String = "When am I free tomorrow?", main: Bool = false) async throws -> (ChatModel, DeviceOperation) {
        let bot = try #require(main ? roster.mainBot : roster.otherBots.first)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(bot, from: roster)
        chat.draft = words
        chat.submitFromDevice(to: target, through: roster)
        let operation = try #require(chat.deviceNotes.max(by: { $0.key < $1.key })?.value)
        #expect(chat.draft.isEmpty)
        #expect(chat.sendCount == 0)
        return (chat, operation)
    }

    private func settle(_ chat: ChatModel) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while chat.pendingDevice != nil {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func reuseAcrossBotsAndRelaunchButNotSignOutOrAnotherGateway() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let (chat, op) = try await ask(roster)
        #expect(op.state == .ask && store.prompts == 0)
        chat.draft = "Next question"
        await op.allow()
        await op.allow()
        try await settle(chat)
        #expect(op.state == .result(.answer("private result")))
        #expect(chat.draft == "Next question")
        chat.leave()
        #expect(chat.deviceNotes.isEmpty)
        let (other, second) = try await ask(roster, main: true)
        try await settle(other)
        #expect(second.state == .result(.answer("private result")))
        #expect(store.prompts == 1 && store.reads == 2)
        op.sources.finishedSetup = true
        let fresh = try await start(gateway)
        #expect(fresh.deviceConnections?.access(.calendar) == .connected)
        #expect(fresh.deviceConnections?.finishedSetup == true)
        let separate = try await Pretend(whenBusy: "devices")
        let another = try await start(separate)
        #expect(another.deviceConnections?.access(.calendar) == .available)
        await fresh.signOut()
        let again = try await start(gateway)
        #expect(again.deviceConnections?.access(.calendar) == .available)
    }

    @Test func interruptedPermissionDoesNotConnectOrContinue() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let (chat, op) = try await ask(roster)
        store.duringRequest = { chat.leave() }
        await op.allow()
        store.duringRequest = nil
        #expect(op.state == .closed)
        #expect(store.reads == 0 && chat.pendingDevice == nil)
        #expect(op.sources.access(.calendar) == .available)
    }

    @Test func deniedLimitedAndDisconnected() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let words = "What's Sam's email?"
        store.grant = .denied
        let (_, op) = try await ask(roster, words)
        await op.allow()
        #expect(op.state == .denied)
        let (_, next) = try await ask(roster, words)
        #expect(next.state == .denied && store.prompts == 1)
        store.os[.contacts] = .limited
        let (chat, limited) = try await ask(roster, words)
        await limited.allow()
        try await settle(chat)
        #expect(limited.sources.limited(.contacts))
        #expect(store.reads == 1 && store.prompts == 1)
        limited.sources.disconnect(.contacts)
        let (_, off) = try await ask(roster, words)
        #expect(off.state == .off && store.reads == 1)
    }

    @Test func foregroundLossInvalidatesReadEvenAfterReturn() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let (chat, op) = try await ask(roster)
        store.duringRead = { op.sources.active = false; op.sources.active = true }
        await op.allow()
        try await settle(chat)
        store.duringRead = nil
        #expect(store.reads == 0 && op.state == .closed)
    }

    @Test func directWriteAndUndoOnceWithNoSavedText() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let (chat, op) = try await ask(roster, "Add oat milk to my reminders")
        await op.allow()
        await op.allow()
        try await settle(chat)
        #expect(store.adds == 1 && !op.sources.reserve(op.id))
        #expect(op.state == .result(.added(list: "personal list", token: "opaque")))
        let file = try #require(op.sources.file)
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(!saved.contains("oat milk") && !saved.contains("personal list") && !saved.contains("demo"))
        chat.leave()
        await op.undo()
        await op.undo()
        #expect(op.state == .removed && store.undos == 1)
        let fresh = try await start(gateway)
        #expect(fresh.deviceConnections?.reserve(op.id) == false)
    }

    @Test func localMacWorkRequiresTheCurrentGatewayKey() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let client = try #require(roster.webClient)
        let key = try #require(await client.macAccessKey())
        let bot = try #require(roster.otherBots.first)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(bot, from: roster)
        var calls = 0
        for scope in ["different-installation", key] {
            let link = MacLink(transport: MacHostTransport(scope: scope) { _ in .object(["ok": .bool(true)]) }) { _, _ in }
            link.setFullAccess(true)
            link.local = { _ in
                calls += 1
                return .toolOutput("synthetic answer")
            }
            roster.macLink = link
            chat.draft = "Check my messages"
            chat.submitFromDevice(to: target, through: roster)
            await chat.settled()
            #expect(calls == (scope == key ? 1 : 0))
        }
        // Retry keeps Mac access.
        chat.retry(bot, through: roster)
        await chat.settled()
        #expect(calls == 2)
        // Hidden page callbacks never get Mac access.
        let went = await chat.send(fromPage: "Check my messages", at: "k", showing: "p", to: bot, through: roster) { true }
        #expect(went)
        await chat.settled()
        #expect(calls == 2)
    }

    @Test func phoneToolBypassesPhraseParsersAndAnswersDirectly() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let sources = try #require(roster.deviceConnections)
        #expect(sources.gatewaySupportsPhoneTool)
        var receivedSources: [String] = []
        sources.phoneToolHandler = { request, _ in
            receivedSources.append(request.source)
            return "phone synthetic answer"
        }
        let bot = try #require(roster.otherBots.first)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(bot, from: roster)
        chat.draft = "Check my phone calendar"
        chat.submitFromDevice(to: target, through: roster)
        #expect(chat.pendingDevice == nil)
        await chat.settled()
        #expect(receivedSources == ["calendar"])
        #expect(chat.items.contains { if case .bot(_, "Phone answered once.") = $0 { true } else { false } })
    }

    @Test func localMacToolReadsStayAvailableWithRemoteAccessOffAndReportFullAccessOffClearly() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let client = try #require(roster.webClient)
        let key = try #require(await client.macAccessKey())
        let link = MacLink(transport: MacHostTransport(scope: key) { _ in .object(["ok": .bool(true)]) }, remoteAccess: false) { _, _ in }
        var localCalls = 0
        link.local = { _ in
            localCalls += 1
            return .toolOutput("synthetic answer")
        }
        roster.macLink = link
        let bot = try #require(roster.otherBots.first)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(bot, from: roster)
        // Safe read succeeds on this Mac even with remoteAccess OFF and fullAccess OFF.
        chat.draft = "Check my messages"
        chat.submitFromDevice(to: target, through: roster)
        await chat.settled()
        #expect(localCalls == 1)
        #expect(chat.items.contains { if case .bot(_, "Mac answered once.") = $0 { true } else { false } })
        // Command with fullAccess OFF does NOT invoke local shell (returns explicit guidance message instead of nil).
        chat.draft = "Run my tests"
        chat.submitFromDevice(to: target, through: roster)
        await chat.settled()
        #expect(localCalls == 1)
        #expect(chat.items.contains { if case .bot(_, "No Mac reply.") = $0 { true } else { false } })
    }

    @Test func olderGatewayWithoutPhoneToolCapabilityKeepsLegacyLocalPath() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let sources = try #require(roster.deviceConnections)
        #expect(!sources.gatewaySupportsPhoneTool)
        sources.phoneToolHandler = { _, _ in "should not run" }
        #expect(!sources.phoneToolEnabled)
        let (chat, op) = try await ask(roster, "When am I free tomorrow?")
        #expect(op.state == .ask)
        #expect(chat.sendCount == 0)
    }

    @Test func manualBotTurnOnPhoneSendsStraightToGatewayWithoutPrivateMacIntercept() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let bot = try #require(roster.otherBots.first)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(bot, from: roster)
        // Natural sentences and "Mac notes: ..." go straight to the bot (no client-side intercept or QR pairing).
        chat.draft = "Check my messages"
        chat.submitFromDevice(to: target, through: roster)
        await chat.settled()
        #expect(chat.sendCount == 1)
    }

    @Test func eligibleReadContinuesInOneRealChatTurn() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        // Plain http to this Mac is trusted, as a home network or Tailscale is.
        let sources = try #require(roster.deviceConnections)
        #expect(sources.policy == (try await roster.liveClient().request("plugin.hermie-device.describe")))
        let (chat, operation) = try await ask(roster, "What's Sam's email?")
        chat.draft = "Keep this draft"
        await operation.allow()
        try await settle(chat)
        await chat.settled()
        #expect(chat.draft == "Keep this draft")
        #expect(operation.submitted && chat.sendCount == 1 && store.reads == 1)
        #expect(chat.items.contains { if case .bot(_, "Read received.") = $0 { true } else { false } })
        #expect(!String(describing: chat.items).contains("private result"))
    }

    @Test func grantCannotReviveAfterRouteChange() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sources = DeviceConnections()
        sources.file = folder.appendingPathComponent("device")
        sources.update(.calendar, permission: .allowed)
        sources.policy = .object(["revision": .string("old")])
        sources.choose(.calendar, enabled: true)
        sources.update(.contacts, permission: .allowed)
        sources.choose(.contacts, enabled: false)
        sources.writes["one"] = DeviceWrite(token: "opaque")
        sources.finishedSetup = true
        #expect(sources.persist())
        let other = DeviceConnections()
        other.file = sources.file
        other.restore()
        #expect(other.choices == [.contacts: false])
        #expect(other.scopeKey == sources.scopeKey)
        #expect(other.finishedSetup)
        #expect(other.writes["one"]?.token == "opaque")
        let returned = DeviceConnections()
        returned.file = sources.file
        returned.policy = sources.policy
        returned.restore()
        #expect(returned.choices == [.contacts: false])
        #expect(returned.scopeKey == sources.scopeKey)
        #expect(!returned.reserve("one"))
    }
}

extension DeviceOperationTests {
    private final class Probe: DeviceCompanion {
        struct Result: DeviceCard {}
        var starts = 0, cancellations = 0
        var resolving: (() -> Void)?
        func handles(_ words: String) -> Bool { words == "Coffee near my next meeting" }
        func begin(_ words: String, guide: Bool, coffeeAdvice: @escaping CoffeeAdvice) -> (any DeviceCard)? {
            guard guide || words == "Coffee near my next meeting" else { return nil }
            starts += 1
            return Result()
        }
        func resolve(_ words: String) async -> DeviceAction? {
            resolving?()
            return .reminders(list: nil)
        }
        func cancelAll() { cancellations += 1 }
        func refresh() {}
    }

    @Test func deviceGuidanceIsAnExplicitQuestion() {
        #expect(DeviceGuide.requested("What can you do on my iPhone?"))
        #expect(DeviceGuide.requested("How do I connect this iPad?"))
        for words in ["Write a script asking what can you do", "help with this bug", "/help", "what can you do?\nadd eggs", "When am I free?"] {
            #expect(!DeviceGuide.requested(words))
        }
    }

    @Test func phoneCardsStayLocalAndClearOnLeave() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let probe = Probe()
        roster.deviceConnections?.companion = probe
        let bot = try #require(roster.otherBots.first)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(bot, from: roster)
        for words in ["What can you do on my iPhone?", "Coffee near my next meeting"] {
            chat.draft = words
            chat.submitFromDevice(to: target, through: roster)
            #expect(chat.draft.isEmpty)
        }
        #expect(probe.starts == 2 && chat.companionNotes.count == 2)
        #expect(chat.sendCount == 0 && chat.deviceNotes.isEmpty)
        chat.leave()
        #expect(chat.companionNotes.isEmpty && probe.cancellations == 1)
    }
}

extension DeviceOperationTests {
    @Test func coffeeAnswersAreHintsOnly() {
        #expect(CoffeePreference.parse("FEWER_CHAINS") == .fewerChains)
        #expect(CoffeePreference.parse("FAVORITE Café Amora") == .favorite("Café Amora"))
        #expect(CoffeePreference.parse("AVOID Starbucks") == .avoid("Starbucks"))
        for input in ["NONE", "FAVORITE coffee", "AVOID chains", "FAVORITE https://example.org",
                      "BAKERY\nROASTER", "AVOID \u{202e}hidden", "ROASTER because you love coffee",
                      "FAVORITE " + String(repeating: "x", count: 61)] {
            #expect(CoffeePreference.parse(input) == nil)
        }
    }

    @Test func adviceUsesOnlyOneExistingProfileAndExpiresWithTheVisit() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        defer { try? FileManager.default.removeItem(at: folder) }
        let roster = try await start(gateway)
        let sources = try #require(roster.deviceConnections)
        let bot = try #require(roster.otherBots.first(where: { $0.chat != nil }))
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(bot, from: roster)
        chat.draft = "I prefer independent coffee shops"
        chat.submit(to: target, through: roster)
        await chat.settled()
        let current = try #require(roster.bots.first(where: { $0.id == bot.id }))
        let sends = chat.sendCount
        let advice = chat.coffeeAdvice(for: current, through: roster, sources: sources)
        #expect(await advice() == .fewerChains)
        #expect(chat.sendCount == sends && chat.draft.isEmpty)
        if let other = roster.bots.first(where: { $0.id != bot.id && $0.chat != nil }) {
            let second = roster.chat(for: ChatTarget(other))
            await second.load(other, from: roster)
            #expect(await second.coffeeAdvice(for: other, through: roster, sources: sources)() == nil)
        }
        chat.draft = "Forget my coffee preferences"
        chat.submit(to: target, through: roster)
        await chat.settled()
        #expect(await advice() == nil)
        #expect(await chat.coffeeAdvice(for: current, through: roster, sources: sources)() == nil)
        chat.draft = "I like coffee roasters"
        chat.submit(to: target, through: roster)
        await chat.settled()
        let fresh = chat.coffeeAdvice(for: current, through: roster, sources: sources)
        #expect(await fresh() == .roaster)
        let delayed = Task { await fresh() }
        try await Task.sleep(for: .milliseconds(100))
        chat.leave()
        #expect(await delayed.value == nil)
        #expect(await fresh() == nil)
    }

    @Test func transientDeviceDescribeFailurePreservesGrantAndRetriesOnReconnect() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        defer { try? FileManager.default.removeItem(at: folder) }
        let initial = try await start(gateway)
        let firstSources = try #require(initial.deviceConnections)
        try #require(firstSources.policy != nil)
        store.os[.calendar] = .allowed
        firstSources.refreshPermissions()
        firstSources.choose(.calendar, enabled: true)
        #expect(firstSources.persist())
        firstSources.finishedSetup = true
        #expect(firstSources.access(.calendar) == .connected)

        // Start a fresh roster on the same gateway, then drop the socket right before startDeviceSources
        // so capabilities/describe fail transiently instead of definitively returning unsupported.
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        #expect(roster.phase == .loaded)
        await roster.webClient?.disconnect()

        await roster.startDeviceSources(store, folder: folder, invite: false)
        let sources = try #require(roster.deviceConnections)
        #expect(sources.pluginPending)
        #expect(sources.policy == nil)

        // Reconnect to the same gateway (same installID) and retry — policy and saved grant recover and stay persisted!
        #expect(await roster.refreshBots())
        await roster.retryPendingDeviceSources()
        #expect(roster.deviceConnections === sources)
        #expect(!sources.pluginPending)
        #expect(sources.policy != nil)
        #expect(sources.access(.calendar) == .connected)

        // Confirm disk state was preserved intact across a subsequent fresh launch too.
        let third = try await start(gateway)
        #expect(third.deviceConnections?.access(.calendar) == .connected)

        // Explicit user toggles made while a probe is pending must survive once the probe settles.
        store.os[.reminders] = .allowed
        let fourth = RosterModel(gateway: (gateway.address, "demo"))
        await fourth.load()
        await fourth.webClient?.disconnect()
        await fourth.startDeviceSources(store, folder: folder, invite: false)
        let pendingSources = try #require(fourth.deviceConnections)
        #expect(pendingSources.pluginPending)
        pendingSources.disconnect(.calendar)
        await pendingSources.connect(.reminders)
        #expect(pendingSources.access(.calendar) == .off)
        #expect(pendingSources.access(.reminders) == .connected)

        #expect(await fourth.refreshBots())
        await fourth.retryPendingDeviceSources()
        #expect(!pendingSources.pluginPending)
        #expect(pendingSources.access(.calendar) == .off)
        #expect(pendingSources.access(.reminders) == .connected)

        // And both explicit changes stay persisted on the next launch.
        let fifth = try await start(gateway)
        #expect(fifth.deviceConnections?.access(.calendar) == .off)
        #expect(fifth.deviceConnections?.access(.reminders) == .connected)
    }
}
