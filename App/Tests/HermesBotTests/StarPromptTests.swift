import Foundation
import Testing
@testable import HermesBot
@testable import HermesBotCore

/// The card asking for a star on GitHub: when it comes, and that it never comes back.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct StarPromptTests {
    private func defaults() -> UserDefaults {
        let name = "StarPromptTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func shows(_ prompt: StarPrompt, within seconds: Double = 3) async -> Bool {
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline {
            if prompt.isShowing { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return prompt.isShowing
    }

    @Test func asksAfterMoreThanFiveMessagesOnceIdle() async {
        let store = defaults()
        let prompt = StarPrompt(defaults: store, isEnabled: true, idle: .milliseconds(100), isInFront: { true })
        for _ in 0..<StarPrompt.messagesBeforeAsking { prompt.messageSent() }
        #expect(await !shows(prompt, within: 1.5))
        prompt.messageSent()
        #expect(await shows(prompt))
        #expect(store.integer(forKey: StarPrompt.sentKey) == 6)
    }

    @Test func waitsWhileTheAppIsNotInFront() async {
        var inFront = false
        let prompt = StarPrompt(defaults: defaults(), isEnabled: true, idle: .milliseconds(100), isInFront: { inFront })
        for _ in 0...StarPrompt.messagesBeforeAsking { prompt.messageSent() }
        #expect(await !shows(prompt, within: 1.5))
        inFront = true
        #expect(await shows(prompt))
    }

    @Test func answeredEitherWayItNeverComesBack() async {
        let store = defaults()
        let first = StarPrompt(defaults: store, isEnabled: true, idle: .milliseconds(100), isInFront: { true })
        for _ in 0...StarPrompt.messagesBeforeAsking { first.messageSent() }
        #expect(await shows(first))
        var opened: URL?
        first.star { opened = $0 }
        #expect(opened == StarPrompt.repository)
        #expect(!first.isShowing)

        // The next run of the app, and many more messages.
        let next = StarPrompt(defaults: store, isEnabled: true, idle: .milliseconds(100), isInFront: { true })
        for _ in 0..<20 { next.messageSent() }
        #expect(await !shows(next, within: 1.5))
    }

    @Test func theCountCarriesOverToTheNextRun() async {
        let store = defaults()
        let first = StarPrompt(defaults: store, isEnabled: true, idle: .milliseconds(100), isInFront: { false })
        for _ in 0..<StarPrompt.messagesBeforeAsking { first.messageSent() }
        // The next run of the app asks after its first message.
        let next = StarPrompt(defaults: store, isEnabled: true, idle: .milliseconds(100), isInFront: { true })
        next.messageSent()
        #expect(await shows(next))
    }

    @Test func asksAtMostOncePerRun() async {
        let store = defaults()
        let prompt = StarPrompt(defaults: store, isEnabled: true, idle: .milliseconds(100), isInFront: { true })
        for _ in 0...StarPrompt.messagesBeforeAsking { prompt.messageSent() }
        #expect(await shows(prompt))
        let counted = store.integer(forKey: StarPrompt.sentKey)
        prompt.messageSent()
        #expect(store.integer(forKey: StarPrompt.sentKey) == counted)
    }

    @Test func nothingIsCountedWhereItIsOff() {
        let store = defaults()
        let prompt = StarPrompt(defaults: store, isEnabled: false, isInFront: { true })
        for _ in 0..<10 { prompt.messageSent() }
        #expect(store.integer(forKey: StarPrompt.sentKey) == 0)
        #expect(!prompt.isShowing)
    }
}
