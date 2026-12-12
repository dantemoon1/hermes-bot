import Foundation
import HermesKit
import Testing
@testable import HermesBot
@testable import HermesBotCore
import PretendGateway

/// Connecting a provider on a gateway that has none, against the pretend gateway.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ProviderSetupTests {
    private final class Flag: @unchecked Sendable {
        var value = false
    }

    private func open(_ pretend: Pretend, store: GatewayStore? = nil) async -> RosterModel {
        let roster = RosterModel(gateway: (pretend.address, "demo"), store: store)
        await roster.load()
        return roster
    }

    private func isolatedStore() -> (GatewayStore, cleanUp: () -> Void) {
        let name = "HermesBotTests.\(UUID().uuidString)"
        let store = GatewayStore(suite: name, service: name)
        return (store, {
            try? store.clear()
            UserDefaults().removePersistentDomain(forName: name)
        })
    }

    private func status(_ pretend: Pretend) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://\(pretend.address)/api/status")!)
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        let (data, _) = try await URLSession.shared.data(for: request)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// A poll made outside the roster, as the browser finishing the sign-in would leave
    /// the session ready before this app had asked about it.
    private func directPoll(_ pretend: Pretend, provider: String, session: String) async throws {
        var request = URLRequest(url: URL(string: "http://\(pretend.address)/api/providers/oauth/\(provider)/poll/\(session)?wait=0")!)
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        _ = try await URLSession.shared.data(for: request)
    }

    private func hold(_ pretend: Pretend, _ what: String) async throws {
        _ = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/hold-\(what)")!)
    }

    private func release(_ pretend: Pretend, _ what: String) async throws {
        _ = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/release-\(what)")!)
    }

    @Test func aGatewayWithoutAProviderAsksOnceAndSkipOrForgettingEndsThat() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let (store, cleanUp) = isolatedStore()
        defer { cleanUp() }
        let forgotten = await open(pretend, store: store)
        #expect(forgotten.needsProvider)
        await forgotten.signOut()
        #expect(!forgotten.needsProvider)

        let roster = await open(pretend)
        #expect(roster.needsProvider)
        roster.skipProvider()
        #expect(!roster.needsProvider)
        // Read again on the same connection in the same run: it is not asked again.
        await roster.load()
        #expect(!roster.needsProvider)
        #expect(!roster.providerUnsettled)

        let ordinary = try await Pretend()
        let other = await open(ordinary)
        #expect(!other.needsProvider)
        #expect(!other.providerUnsettled)
    }

    @Test func botsAreNeverPublishedWithTheProviderQuestionNeitherOpenNorAnswered() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        let flashed = Flag()
        roster.botsPublishedForTests = { [weak roster] in
            guard let roster else { return }
            if !roster.bots.isEmpty, !roster.needsProvider, !roster.providerUnsettled { flashed.value = true }
        }
        await roster.load()
        #expect(!flashed.value)
        #expect(roster.needsProvider)
        #expect(!roster.providerUnsettled)
    }

    @Test func aSlowProviderAnswerHoldsTheWindowOnlyForTheCap() async throws {
        let pretend = try await Pretend(whenBusy: "provider-slow")
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        let loading = Task { await roster.load() }

        var turnedAt: Date?
        let findingEnds = Date.now.addingTimeInterval(2)
        while turnedAt == nil, Date.now < findingEnds {
            if roster.providerUnsettled { turnedAt = .now }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = try #require(turnedAt)
        while roster.providerUnsettled, Date.now < started.addingTimeInterval(3) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!roster.providerUnsettled)
        #expect(Date.now.timeIntervalSince(started) < 2.8)
        #expect(roster.phase == .loaded)
        #expect(!roster.bots.isEmpty)
        #expect(!roster.needsProvider)

        await loading.value
        #expect(!roster.providerUnsettled)
        #expect(!roster.needsProvider)
    }

    @Test func aRefusedKeySavesNothingAndAGoodKeyConnectsTheMainBot() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let providers = try await roster.setupProviders()
        let openrouter = try #require(providers.first { $0.id == "openrouter" })

        #expect(try await roster.connectProviderKey("bad", provider: openrouter) == .refused("The provider refused that key."))
        #expect(roster.needsProvider)
        #expect(try await status(pretend)["saved_key_providers"] as? [String] == [])
        #expect(roster.mainBot?.model == "orbit-mini")

        #expect(try await roster.connectProviderKey("good-key", provider: openrouter) == .saved(checked: true))
        let main = try #require(roster.mainBot)
        #expect(main.provider == "openrouter")
        #expect(main.model == "openrouter-chat")
        #expect(try await status(pretend)["saved_key_providers"] as? [String] == ["openrouter"])
        roster.providerConnected()
        #expect(!roster.needsProvider)
    }

    @Test func aKeyThatCannotBeCheckedIsStillSaved() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let openai = try #require(await roster.setupProviders().first { $0.id == "openai" })
        #expect(try await roster.connectProviderKey("not-checked", provider: openai) == .saved(checked: false))
        #expect(roster.mainBot?.provider == "openai")
    }

    @Test func aDeviceCodeSignInApprovesAndTheMainBotGetsItsModel() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let providers = try await roster.setupProviders()
        #expect(providers.map(\.id) == ["nous", "anthropic-oauth", "openrouter", "anthropic", "openai"])
        #expect(providers.map(\.way).prefix(2) == [.deviceCode, .pastedCode])
        let nous = try #require(providers.first)

        let start = try await roster.startProviderSignIn(nous.id)
        guard case .deviceCode(let session, let userCode, _, _) = start else {
            Issue.record("Nous did not start as a device-code sign-in")
            return
        }
        #expect(userCode == "WDJB-MJHT")
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .pending)
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))
        await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes")
        #expect(roster.mainBot?.provider == "nous")
        #expect(roster.mainBot?.model == "nous-hermes")
    }


    @Test func aPastedCodeSignInResolvesTheProviderSlugAndConnectsTheMainBot() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let claude = try #require(await roster.setupProviders().first { $0.id == "anthropic-oauth" })
        let start = try await roster.startProviderSignIn(claude.id)
        guard case .pastedCode(let session, _, _) = start else {
            Issue.record("Claude did not start as a pasted-code sign-in")
            return
        }
        #expect(try await roster.submitProviderSignInCode("good", provider: claude.id, session: session) == .approved(model: "claude-sonnet"))
        await roster.providerSignInApproved(provider: claude.id, model: "claude-sonnet")
        #expect(roster.mainBot?.provider == "anthropic")
        #expect(roster.mainBot?.model == "claude-sonnet")
    }

    @Test func providerApprovalWithoutAModelReadsTheProviderBack() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let claude = try #require(await roster.setupProviders().first { $0.id == "anthropic-oauth" })
        let start = try await roster.startProviderSignIn(claude.id)
        guard case .pastedCode(let session, _, _) = start else { return }
        _ = try await roster.submitProviderSignInCode("good", provider: claude.id, session: session)
        await roster.providerSignInApproved(provider: claude.id, model: nil)
        #expect(roster.mainBot?.provider == "anthropic")
        #expect(roster.mainBot?.model == "claude-sonnet")
    }

    @Test func aGatewayLeftDuringKeyValidationNeverGetsTheKey() async throws {
        let pretend = try await Pretend(whenBusy: "validate-slow")
        let (store, cleanUp) = isolatedStore()
        defer { cleanUp() }
        let roster = await open(pretend, store: store)
        let openrouter = try #require(await roster.setupProviders().first { $0.id == "openrouter" })
        let connecting = Task { try await roster.connectProviderKey("good-key", provider: openrouter) }
        try await Task.sleep(for: .milliseconds(100))
        await roster.signOut()
        await #expect(throws: CancellationError.self) { try await connecting.value }
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await status(pretend)["saved_key_providers"] as? [String] == [])
    }


    @Test func aSignInApprovalOrCancelAfterLeavingItsGatewayNeverReachesTheNewOne() async throws {
        let first = try await Pretend(whenBusy: "no-provider")
        let second = try await Pretend(whenBusy: "no-provider")
        let (store, cleanUp) = isolatedStore()
        defer { cleanUp() }
        let roster = await open(first, store: store)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session

        #expect(await roster.connect(address: second.address, token: "demo") == nil)
        let before = try await status(second)
        await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session)
        await roster.cancelProviderSignIn(session: session)
        let after = try await status(second)

        #expect(after["model_options_reads"] as? Int == before["model_options_reads"] as? Int)
        #expect(after["profiles_configured"] as? Int == before["profiles_configured"] as? Int)
        #expect(after["oauth_ended"] as? [String] == before["oauth_ended"] as? [String])
        #expect(roster.needsProvider)
        #expect(roster.mainBot?.provider == "northwind")
    }

    @Test func aKeyForTheMainBotsOwnProviderLeavesItsModelAlone() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-key-northwind")
        let roster = await open(pretend)
        let northwind = try #require(await roster.setupProviders().first { $0.id == "northwind" })
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")

        #expect(try await roster.connectProviderKey("good-key", provider: northwind) == .saved(checked: true))
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")
    }

    @Test func aCostlyModelAnsweredConfirmRequiredIsRetriedWithConfirmation() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-costly-key")
        let roster = await open(pretend)
        let northwind = try #require(await roster.setupProviders().first { $0.id == "northwind" })
        #expect(roster.mainBot?.provider == "lumen")
        #expect(roster.mainBot?.model == "lumen-6")

        #expect(try await roster.connectProviderKey("good-key", provider: northwind) == .saved(checked: true))
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-max")
    }


    @Test func cancellingASignInDuringApprovalStopsBeforeTheModelSave() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-model-options-slow")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .pending)
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))
        let before = try await status(pretend)["profiles_configured"] as? Int

        let approval = Task { await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session) }
        try await Task.sleep(for: .milliseconds(100))
        await roster.cancelProviderSignIn(session: session)
        await approval.value

        #expect(try await status(pretend)["profiles_configured"] as? Int == before)
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")
    }

    @Test func twoApprovalsForOneSessionSaveTheModelOnce() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-model-options-slow")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .pending)
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))
        let before = try #require(try await status(pretend)["profiles_configured"] as? Int)

        let first = Task { await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session) }
        let second = Task { await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session) }
        await first.value
        await second.value

        #expect(try await status(pretend)["profiles_configured"] as? Int == before + 1)
        #expect(roster.mainBot?.provider == "nous")
        #expect(roster.mainBot?.model == "nous-hermes")
    }

    @Test func aSignInStatusStillAnswersWhileItsApprovalIsInFlight() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-model-options-slow")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .pending)
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))

        let approval = Task { await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))
        await approval.value
    }

    @Test func aKeySaveWaitsForTheSettingsProviderStatus() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-provider-status-slow")
        let roster = await open(pretend)
        let openrouter = try #require(await roster.setupProviders().first { $0.id == "openrouter" })
        roster.addProvider()

        _ = try await roster.saveProviderKey("good-key", provider: openrouter.id)

        #expect(roster.mainBot?.provider == "openrouter")
        #expect(roster.mainBot?.model == "openrouter-chat")
    }


    @Test func cancellingASignInStopsAQueuedModelSave() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-settings-write-held")
        let roster = await open(pretend)
        let main = try #require(roster.mainBot)
        let before = try #require(try await status(pretend)["profiles_configured"] as? Int)
        let reasoning = Task { await roster.setReasoning(.high, for: main) }
        try await Task.sleep(for: .milliseconds(100))

        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .pending)
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))
        let readsBefore = try #require(try await status(pretend)["model_options_reads"] as? Int)
        let approval = Task { await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session) }
        let deadline = Date.now.addingTimeInterval(0.3)
        while (try await status(pretend)["model_options_reads"] as? Int) == readsBefore, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(Date.now < deadline)
        try await Task.sleep(for: .milliseconds(20))
        await roster.cancelProviderSignIn(session: session)
        try await release(pretend, "settings-write")

        #expect(await reasoning.value == nil)
        await approval.value
        #expect(try await status(pretend)["profiles_configured"] as? Int == before)
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")
    }

    @Test func anOldGatewayApprovalLeavesTheNewGatewaysSameSessionAlone() async throws {
        let first = try await Pretend(whenBusy: "no-provider-model-options-gated")
        let second = try await Pretend(whenBusy: "no-provider")
        let (store, cleanUp) = isolatedStore()
        defer { cleanUp() }
        let roster = await open(first, store: store)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .pending)
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))
        let readsBefore = try #require(try await status(first)["model_options_reads"] as? Int)
        try await hold(first, "model-options")
        let approval = Task { await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session) }
        let deadline = Date.now.addingTimeInterval(0.5)
        while (try await status(first)["model_options_reads"] as? Int) == readsBefore, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(Date.now < deadline)

        #expect(await roster.connect(address: second.address, token: "demo") == nil)
        let restarted = try await roster.startProviderSignIn(nous.id)
        #expect(restarted.session == session)
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .pending)
        try await release(first, "model-options")
        await approval.value

        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")
        #expect(try await status(first)["profiles_configured"] as? Int == 0)
        #expect(try await status(second)["profiles_configured"] as? Int == 0)
    }

    @Test func leavingAPendingSignInCancelsItAndForgetsItsBinding() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session

        #expect(await roster.leaveProviderSignIn(provider: nous.id, session: session) == false)

        #expect(try await status(pretend)["oauth_ended"] as? [String] == [session])
        await #expect(throws: CancellationError.self) {
            try await roster.providerSignInStatus(nous.id, session: session, wait: .zero)
        }
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")
    }

    @Test func leavingAnApprovedSignInTakesUpItsApproval() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session
        try await directPoll(pretend, provider: nous.id, session: session)
        let configuredBefore = try #require(try await status(pretend)["profiles_configured"] as? Int)

        #expect(await roster.leaveProviderSignIn(provider: nous.id, session: session))

        #expect(try await status(pretend)["profiles_configured"] as? Int == configuredBefore + 1)
        #expect(roster.mainBot?.provider == "nous")
        #expect(roster.mainBot?.model == "nous-hermes")
        #expect(try await status(pretend)["oauth_ended"] as? [String] == [])
    }

    @Test func leavingWhileAnApprovalIsInFlightNeitherCancelsNorStopsIt() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-model-options-gated")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .pending)
        #expect(try await roster.providerSignInStatus(nous.id, session: session, wait: .milliseconds(20)) == .approved(model: "nous-hermes"))
        let readsBefore = try #require(try await status(pretend)["model_options_reads"] as? Int)
        let configuredBefore = try #require(try await status(pretend)["profiles_configured"] as? Int)
        try await hold(pretend, "model-options")
        let approval = Task { await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session) }
        let deadline = Date.now.addingTimeInterval(0.5)
        while (try await status(pretend)["model_options_reads"] as? Int) == readsBefore, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(Date.now < deadline)

        #expect(await roster.leaveProviderSignIn(provider: nous.id, session: session))

        #expect(try await status(pretend)["oauth_ended"] as? [String] == [])
        try await release(pretend, "model-options")
        await approval.value
        #expect(try await status(pretend)["profiles_configured"] as? Int == configuredBefore + 1)
        #expect(roster.mainBot?.provider == "nous")
        #expect(roster.mainBot?.model == "nous-hermes")
    }

    /// Back's last look is answered "pending" while the poll, a moment later, takes up the
    /// approval: leaving sees the approval under way and leaves it alone, rather than
    /// cancelling the sign-in and taking the binding the approval needs to give the model.
    @Test func anApprovalBegunWhileLeavingAsksIsNeitherCancelledNorStopped() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider-model-options-gated")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let session = try await roster.startProviderSignIn(nous.id).session
        try await hold(pretend, "model-options")

        let leaving = Task { await roster.leaveProviderSignIn(provider: nous.id, session: session) }
        // Leaving asks the gateway (its first poll, so "pending"); the approval begins meanwhile
        // and waits on the models while leaving decides.
        await Task.yield()
        let approval = Task { await roster.providerSignInApproved(provider: nous.id, model: "nous-hermes", session: session) }

        #expect(await leaving.value)
        // The browser's approval lands on the gateway (its second poll), then the models come.
        try await directPoll(pretend, provider: nous.id, session: session)
        try await release(pretend, "model-options")
        await approval.value
        #expect(try await status(pretend)["oauth_ended"] as? [String] == [])
        #expect(roster.mainBot?.provider == "nous")
        #expect(roster.mainBot?.model == "nous-hermes")
    }

    /// A sign-in still waiting when its gateway is left is ended there, since nothing will
    /// take it up now, and nothing of it reaches the new gateway.
    @Test func aSignInStillWaitingIsCancelledOnTheGatewayLeft() async throws {
        let first = try await Pretend(whenBusy: "no-provider")
        let second = try await Pretend(whenBusy: "no-provider")
        let (store, cleanUp) = isolatedStore()
        defer { cleanUp() }
        let roster = await open(first, store: store)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let session = try await roster.startProviderSignIn(nous.id).session

        #expect(await roster.connect(address: second.address, token: "demo") == nil)
        let deadline = Date.now.addingTimeInterval(5)
        while (try await status(first)["oauth_ended"] as? [String]) != [session] {
            try #require(Date.now < deadline, "The sign-in was not cancelled on the gateway left")
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await status(second)["oauth_ended"] as? [String] == [])
    }

    /// The same for Hermes on this Mac, whose every request needs a pass from its helper:
    /// the helper is stopped only once the sign-in has been ended there.
    @Test func aSignInWaitingOnThisMacIsCancelledThereWhenItIsLeft() async throws {
        let local = try await Pretend(whenBusy: "tickets-no-provider")
        let remote = try await Pretend()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tools/fake-hermes.py")
        let command = folder.appendingPathComponent("hermes")
        try Data("#!/bin/sh\nexec /usr/bin/env python3 '\(script.path)' 'http://\(local.address)' \"$@\"\n".utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let (store, cleanUp) = isolatedStore()
        defer { cleanUp() }
        let roster = RosterModel(store: store, readsEnvironment: false, hermesCommand: command)
        #expect(await roster.connectToThisMac() == nil)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let session = try await roster.startProviderSignIn(nous.id).session

        #expect(await roster.connect(address: remote.address, token: "demo") == nil)
        let deadline = Date.now.addingTimeInterval(5)
        while (try await status(local)["oauth_ended"] as? [String]) != [session] {
            try #require(Date.now < deadline, "The sign-in was not cancelled on this Mac")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A sign-in ended on the gateway's side (by another app, or let go of there) answers the
    /// step's poll as cancelled, which ends the step's waiting with words of its own, as a
    /// failure or running out does. (The Mac's step once took no notice of it and sat waiting.)
    @Test func aSignInCancelledOnTheGatewayEndsTheWaitWithWordsOfItsOwn() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let claude = try #require(await roster.setupProviders().first { $0.id == "anthropic-oauth" })
        let session = try await roster.startProviderSignIn(claude.id).session
        #expect(try await roster.providerSignInStatus(claude.id, session: session, wait: .zero) == .pending)

        var request = URLRequest(url: URL(string: "http://\(pretend.address)/api/providers/oauth/sessions/\(session)")!)
        request.httpMethod = "DELETE"
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        _ = try await URLSession.shared.data(for: request)

        let status = try await roster.providerSignInStatus(claude.id, session: session, wait: .zero)
        #expect(status == .cancelled)
        #expect(status.unfinished == "That sign-in was cancelled. Try again.")
        // Every other ending says something too; only waiting and approval say nothing.
        #expect(SignInStatus.expired.unfinished == "That sign-in ran out. Try again.")
        #expect(SignInStatus.failed(nil).unfinished == "That sign-in didn't finish. Try again.")
        #expect(SignInStatus.failed("Claude did not accept that code.").unfinished == "Claude did not accept that code.")
        #expect(SignInStatus.pending.unfinished == nil)
        #expect(SignInStatus.approved(model: nil).unfinished == nil)
    }

    @Test func secretRedactionRemovesEveryOccurrence() {
        #expect(redactingSecrets("bad abc middle abc end", secrets: ["abc", ""]) == "bad ••• middle ••• end")
    }

    @Test func settingsCanOfferAProviderOnlyOnceTheGatewayAnswers() async throws {
        let ordinary = try await Pretend()
        let roster = await open(ordinary)
        #expect(roster.canAddProvider)
        #expect(!roster.needsProvider)

        let unsupported = try await Pretend(whenBusy: "provider-unsupported")
        let old = await open(unsupported)
        #expect(!old.canAddProvider)
        #expect(!old.needsProvider)
    }

    @Test func addingFromSettingsCanBeCancelledAndOpenedAgain() async throws {
        let pretend = try await Pretend()
        let roster = await open(pretend)

        roster.addProvider()
        #expect(roster.needsProvider)
        #expect(roster.providerAddedFromSettings)

        roster.cancelAddingProvider()
        #expect(!roster.needsProvider)
        #expect(!roster.providerAddedFromSettings)

        roster.addProvider()
        #expect(roster.needsProvider)
        #expect(roster.providerAddedFromSettings)

        let unsupported = try await Pretend(whenBusy: "provider-unsupported")
        let old = await open(unsupported)
        old.addProvider()
        #expect(!old.needsProvider)
        #expect(!old.providerAddedFromSettings)
    }

    @Test func aSecondProviderLeavesTheMainBotOnItsModel() async throws {
        let pretend = try await Pretend()
        let roster = await open(pretend)
        let main = try #require(roster.mainBot)
        #expect(main.provider == "northwind")
        #expect(main.model == "orbit-mini")
        let savesBefore = roster.modelSaves(of: main)
        let openrouter = try #require(await roster.setupProviders().first { $0.id == "openrouter" })

        roster.addProvider()
        #expect(try await roster.connectProviderKey("good-key", provider: openrouter) == .saved(checked: true))
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")
        #expect(roster.modelSaves(of: main) == savesBefore)
        #expect(try await status(pretend)["saved_key_providers"] as? [String] == ["openrouter"])
    }

    @Test func aFreshInstallAsksForAProviderAndConnectingGivesTheMainBotItsModel() async throws {
        let pretend = try await Pretend(whenBusy: "fresh-install")
        let roster = await open(pretend)
        #expect(roster.needsProvider)
        #expect(roster.canAddProvider)

        let openrouter = try #require(await roster.setupProviders().first { $0.id == "openrouter" })
        #expect(try await roster.connectProviderKey("good-key", provider: openrouter) == .saved(checked: true))
        #expect(roster.mainBot?.provider == "openrouter")
        #expect(roster.mainBot?.model == "openrouter-chat")
    }

    @Test func afterSkipSettingsCanStillAddTheFirstProviderAndGiveTheMainBotItsModel() async throws {
        let pretend = try await Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        #expect(roster.needsProvider)
        roster.skipProvider()
        #expect(!roster.needsProvider)
        #expect(roster.canAddProvider)

        roster.addProvider()
        #expect(roster.needsProvider)
        #expect(roster.providerAddedFromSettings)
        let openrouter = try #require(await roster.setupProviders().first { $0.id == "openrouter" })
        #expect(try await roster.connectProviderKey("good-key", provider: openrouter) == .saved(checked: true))
        #expect(roster.mainBot?.provider == "openrouter")
        #expect(roster.mainBot?.model == "openrouter-chat")
    }
}
