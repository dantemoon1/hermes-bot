#if DEBUG && targetEnvironment(simulator)
import Foundation
import Testing
@testable import Hermes_Bot

struct SignInSampleTests {
    private func fixture(enabled: Bool = true, fixed: Bool = true, port: Int = 9197, address: String = "127.0.0.1:9197",
                         profile: String = "trips", session: String = "chat-northstar") -> SignInFixture? {
        SignInFixture(enabled: enabled, port: port, fixed: fixed, address: address, profile: profile, session: session)
    }

    private func sample(_ state: SignInFixture.Snapshot.State = .waiting, request: UUID = UUID(),
                        seconds: Double = 100) -> SignInFixture.Snapshot {
        .init(request: request, state: state, profile: "trips", session: "chat-northstar", row: 2, seconds: seconds)
    }

    @Test func onlyOnThePretendGateway() throws {
        let endpoint = try #require(fixture())
        let read = try endpoint.request(nil)
        #expect(read.url?.absoluteString == "http://127.0.0.1:9197/fixture/northstar")
        #expect(read.httpMethod == "GET")
        #expect(read.httpBody == nil)
        #expect(fixture(enabled: false) == nil)
        #expect(fixture(fixed: false) == nil)
        #expect(fixture(port: 22, address: "127.0.0.1:22") == nil)
        #expect(fixture(address: "127.0.0.1:9198") == nil)
        #expect(fixture(address: "northstar.example") == nil)
        #expect(fixture(profile: "default") == nil)
        #expect(fixture(session: "chat-trips") == nil)
    }

    @Test func onlyDemoCanCompleteAndOnlyTheDecisionLeavesTheCard() throws {
        let endpoint = try #require(fixture())
        let pending = sample()
        var card = SignInSampleState()
        card.update(pending, since: .now)
        card.open()
        card.type("a different value")
        #expect(card.password.isEmpty)
        card.type("dem")
        card.submit(.complete)
        #expect(card.sending == nil)
        card.type("demo")
        card.submit(.complete)
        card.submit(.skip)
        #expect(!card.expanded && card.password.isEmpty)
        let post = try endpoint.request(card.sending)
        #expect(post.httpMethod == "POST")
        let data = try #require(post.httpBody)
        let body = try JSONDecoder().decode([String: String].self, from: data)
        #expect(body == ["request": pending.request.uuidString, "action": "complete"])
        card.pause()
        #expect(card.sending == nil)
        card.open()
        #expect(!card.expanded)
    }

    @Test func cancellationIsLocalAndSkipIsExplicit() {
        let pending = sample()
        var card = SignInSampleState()
        card.update(pending, since: .now)
        card.open()
        card.type("demo")
        card.update(pending, since: .now)
        #expect(card.canContinue)
        card.cancel()
        #expect(!card.expanded && card.password.isEmpty)
        #expect(card.sending == nil)
        card.submit(.skip)
        #expect(card.sending == .init(request: pending.request, action: .skip))
    }

    @Test func lostReplyChecksStatusWithoutRepeatingTheDecision() {
        var card = SignInSampleState()
        card.lostConnection()
        #expect(card.unavailable && !card.settled)
        let pending = sample()
        card.update(pending, since: .now)
        #expect(!card.unavailable)
        card.open()
        card.type("demo")
        card.submit(.complete)
        #expect(card.sending != nil)
        card.lostConnection()
        card.open()
        card.submit(.skip)
        #expect(card.unavailable && !card.expanded && card.password.isEmpty && card.sending == nil)
        card.update(sample(.completed, request: pending.request), since: .now)
        #expect(!card.unavailable && card.settled && card.sending == nil)
        card.lostConnection()
        #expect(!card.unavailable && card.state == .completed)
    }

    @Test func terminalUpdatesAndRelaunchKeepOneIdentity() {
        for state in [SignInFixture.Snapshot.State.completed, .skipped, .expired, .elsewhere] {
            let pending = sample()
            let settled = sample(state, request: pending.request)
            var card = SignInSampleState()
            card.update(pending, since: .now)
            card.open()
            card.type("demo")
            card.update(settled, since: .now)
            #expect(card.password.isEmpty && !card.expanded)
            card.submit(.skip)
            #expect(card.sending == nil)
            var reopened = SignInSampleState()
            reopened.update(settled, since: .now)
            #expect(card.request == pending.request && reopened.request == card.request)
            #expect(card.state == state && reopened.state == state)
        }
    }

    @Test func aNewRequestOrBackgroundClearsInputAndElapsedRequestsCannotSubmit() {
        var card = SignInSampleState()
        card.update(sample(), since: .now)
        card.open()
        card.type("demo")
        let next = sample()
        card.update(next, since: .now)
        #expect(!card.expanded && card.password.isEmpty)
        card.open()
        card.type("demo")
        card.pause()
        #expect(!card.expanded && card.password.isEmpty)
        card.update(next, since: .now - .seconds(101))
        card.open()
        card.submit(.skip)
        #expect(!card.expanded && card.sending == nil)
    }
}
#endif
