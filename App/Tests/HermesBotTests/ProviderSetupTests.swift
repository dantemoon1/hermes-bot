import Foundation
import HermesKit
import Testing
@testable import HermesBot

/// Connecting a provider on a gateway that has none, against the pretend gateway.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ProviderSetupTests {
    private final class Flag: @unchecked Sendable {
        var value = false
    }

    private func open(_ pretend: SendingTests.Pretend, store: GatewayStore? = nil) async -> RosterModel {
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

    private func status(_ pretend: SendingTests.Pretend) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://\(pretend.address)/api/status")!)
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        let (data, _) = try await URLSession.shared.data(for: request)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// A poll made outside the roster, as the browser finishing the sign-in would leave
    /// the session ready before this app had asked about it.
    private func directPoll(_ pretend: SendingTests.Pretend, provider: String, session: String) async throws {
        var request = URLRequest(url: URL(string: "http://\(pretend.address)/api/providers/oauth/\(provider)/poll/\(session)?wait=0")!)
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        _ = try await URLSession.shared.data(for: request)
    }

    private func hold(_ pretend: SendingTests.Pretend, _ what: String) async throws {
        _ = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/hold-\(what)")!)
    }

    private func release(_ pretend: SendingTests.Pretend, _ what: String) async throws {
        _ = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/release-\(what)")!)
    }

    @Test func aGatewayWithoutAProviderAsksOnceAndSkipOrForgettingEndsThat() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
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

        let ordinary = try await SendingTests.Pretend()
        let other = await open(ordinary)
        #expect(!other.needsProvider)
        #expect(!other.providerUnsettled)
    }

    @Test func botsAreNeverPublishedWithTheProviderQuestionNeitherOpenNorAnswered() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "provider-slow")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let openai = try #require(await roster.setupProviders().first { $0.id == "openai" })
        #expect(try await roster.connectProviderKey("not-checked", provider: openai) == .saved(checked: false))
        #expect(roster.mainBot?.provider == "openai")
    }

    @Test func aDeviceCodeSignInApprovesAndTheMainBotGetsItsModel() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "validate-slow")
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
        let first = try await SendingTests.Pretend(whenBusy: "no-provider")
        let second = try await SendingTests.Pretend(whenBusy: "no-provider")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider-key-northwind")
        let roster = await open(pretend)
        let northwind = try #require(await roster.setupProviders().first { $0.id == "northwind" })
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")

        #expect(try await roster.connectProviderKey("good-key", provider: northwind) == .saved(checked: true))
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")
    }

    @Test func aCostlyModelAnsweredConfirmRequiredIsRetriedWithConfirmation() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider-costly-key")
        let roster = await open(pretend)
        let northwind = try #require(await roster.setupProviders().first { $0.id == "northwind" })
        #expect(roster.mainBot?.provider == "lumen")
        #expect(roster.mainBot?.model == "lumen-6")

        #expect(try await roster.connectProviderKey("good-key", provider: northwind) == .saved(checked: true))
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-max")
    }


    @Test func cancellingASignInDuringApprovalStopsBeforeTheModelSave() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider-model-options-slow")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider-model-options-slow")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider-model-options-slow")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider-provider-status-slow")
        let roster = await open(pretend)
        let openrouter = try #require(await roster.setupProviders().first { $0.id == "openrouter" })
        roster.addProvider()

        _ = try await roster.saveProviderKey("good-key", provider: openrouter.id)

        #expect(roster.mainBot?.provider == "openrouter")
        #expect(roster.mainBot?.model == "openrouter-chat")
    }


    @Test func cancellingASignInStopsAQueuedModelSave() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider-settings-write-held")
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
        let first = try await SendingTests.Pretend(whenBusy: "no-provider-model-options-gated")
        let second = try await SendingTests.Pretend(whenBusy: "no-provider")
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
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session

        await roster.leaveProviderSignIn(provider: nous.id, session: session)

        #expect(try await status(pretend)["oauth_ended"] as? [String] == [session])
        await #expect(throws: CancellationError.self) {
            try await roster.providerSignInStatus(nous.id, session: session, wait: .zero)
        }
        #expect(roster.mainBot?.provider == "northwind")
        #expect(roster.mainBot?.model == "orbit-mini")
    }

    @Test func leavingAnApprovedSignInTakesUpItsApproval() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
        let roster = await open(pretend)
        let nous = try #require(await roster.setupProviders().first { $0.id == "nous" })
        let start = try await roster.startProviderSignIn(nous.id)
        let session = start.session
        try await directPoll(pretend, provider: nous.id, session: session)
        let configuredBefore = try #require(try await status(pretend)["profiles_configured"] as? Int)

        await roster.leaveProviderSignIn(provider: nous.id, session: session)

        #expect(try await status(pretend)["profiles_configured"] as? Int == configuredBefore + 1)
        #expect(roster.mainBot?.provider == "nous")
        #expect(roster.mainBot?.model == "nous-hermes")
        #expect(try await status(pretend)["oauth_ended"] as? [String] == [])
    }

    @Test func leavingWhileAnApprovalIsInFlightNeitherCancelsNorStopsIt() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider-model-options-gated")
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

        await roster.leaveProviderSignIn(provider: nous.id, session: session)

        #expect(try await status(pretend)["oauth_ended"] as? [String] == [])
        try await release(pretend, "model-options")
        await approval.value
        #expect(try await status(pretend)["profiles_configured"] as? Int == configuredBefore + 1)
        #expect(roster.mainBot?.provider == "nous")
        #expect(roster.mainBot?.model == "nous-hermes")
    }

    @Test func secretRedactionRemovesEveryOccurrence() {
        #expect(redactingSecrets("bad abc middle abc end", secrets: ["abc", ""]) == "bad ••• middle ••• end")
    }

    @Test func settingsCanOfferAProviderOnlyOnceTheGatewayAnswers() async throws {
        let ordinary = try await SendingTests.Pretend()
        let roster = await open(ordinary)
        #expect(roster.canAddProvider)
        #expect(!roster.needsProvider)

        let unsupported = try await SendingTests.Pretend(whenBusy: "provider-unsupported")
        let old = await open(unsupported)
        #expect(!old.canAddProvider)
        #expect(!old.needsProvider)
    }

    @Test func addingFromSettingsCanBeCancelledAndOpenedAgain() async throws {
        let pretend = try await SendingTests.Pretend()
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

        let unsupported = try await SendingTests.Pretend(whenBusy: "provider-unsupported")
        let old = await open(unsupported)
        old.addProvider()
        #expect(!old.needsProvider)
        #expect(!old.providerAddedFromSettings)
    }

    @Test func aSecondProviderLeavesTheMainBotOnItsModel() async throws {
        let pretend = try await SendingTests.Pretend()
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
        let pretend = try await SendingTests.Pretend(whenBusy: "fresh-install")
        let roster = await open(pretend)
        #expect(roster.needsProvider)
        #expect(roster.canAddProvider)

        let openrouter = try #require(await roster.setupProviders().first { $0.id == "openrouter" })
        #expect(try await roster.connectProviderKey("good-key", provider: openrouter) == .saved(checked: true))
        #expect(roster.mainBot?.provider == "openrouter")
        #expect(roster.mainBot?.model == "openrouter-chat")
    }

    @Test func afterSkipSettingsCanStillAddTheFirstProviderAndGiveTheMainBotItsModel() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "no-provider")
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
