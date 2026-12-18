import Foundation
import HermesBotCore
import Testing
@testable import Hermes_Bot

@MainActor
struct VoiceTests {
    @Test func tapLocksHoldReviewsAndSlideChoosesAnAxis() {
        #expect(VoicePress.action(translation: .zero) == .holding)
        #expect(VoicePress.action(translation: .zero, releasedAfter: 0.1) == .lock)
        #expect(VoicePress.action(translation: .zero, releasedAfter: 0.5) == .review)
        #expect(VoicePress.action(translation: CGSize(width: -24, height: -25)) == .holding)
        #expect(VoicePress.action(translation: CGSize(width: -96, height: -60)) == .cancel)
        #expect(VoicePress.action(translation: CGSize(width: -92, height: -120)) == .lock)
        #expect(VoicePress.action(translation: CGSize(width: 8, height: -56), releasedAfter: 0.8) == .lock)
    }

    @Test func shortcutBelongsToOneConversationAndExpires() {
        let owner = RosterModel(readsEnvironment: false)
        let other = RosterModel(readsEnvironment: false)
        let shortcut = VoiceShortcut()
        let now = ContinuousClock.now
        shortcut.request("group:trips", in: owner, now: now)
        #expect(!shortcut.take("group:trips", in: other))
        #expect(!shortcut.take("trips", in: owner))
        #expect(shortcut.take("group:trips", in: owner, now: now + .seconds(2)))
        #expect(!shortcut.take("group:trips", in: owner))
        shortcut.request("trips", in: owner, now: now)
        #expect(!shortcut.take("trips", in: owner, now: now + .seconds(15)))
        shortcut.request("trips", in: owner)
        shortcut.cancel()
        #expect(!shortcut.take("trips", in: owner))
        // A gateway can be replaced at the same address on the same roster.
        shortcut.request("trips", in: owner)
        owner.loadCount += 1
        #expect(!shortcut.take("trips", in: owner))
    }

    @Test func recordingFileSurvivesHandoffOnlyUntilRead() async throws {
        var file: VoiceClip? = try VoiceClip()
        let url = try #require(file?.url)
        let bytes = Data("audio".utf8)
        try bytes.write(to: url)
        let chat = RosterModel(readsEnvironment: false).chat(for: .draft())
        let expected = chat.expect(1)
        file?.keepWhileReading { chat.filesBeingRead > 0 }
        file = nil
        try await Task.sleep(for: .milliseconds(150))
        #expect(try Data(contentsOf: url) == bytes)
        chat.attach([url], expected: expected)
        for _ in 0..<200 where FileManager.default.fileExists(atPath: url.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(chat.attachments.first?.data == bytes)
        #expect(chat.attachments.first?.name == "Voice message.m4a")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    #if DEBUG
    @Test func cancellationAndLockAreFinalForThatGesture() {
        let voice = VoiceRecorder()
        voice.fixture = true
        voice.begin(held: true)
        voice.move(.cancel)
        voice.move(.review)
        #expect(voice.phase == .idle)
        voice.begin(held: true)
        voice.move(.lock)
        voice.move(.cancel)
        voice.move(.review)
        #expect(voice.phase == .locked)
        voice.discard()
        #expect(voice.phase == .idle)
    }

    @Test func interruptionPreservesReviewAndEditsForThisChatOnly() async throws {
        let chat = RosterModel(readsEnvironment: false).chat(for: .draft())
        let other = RosterModel(readsEnvironment: false).chat(for: .draft())
        let voice = VoiceRecorder.draft(for: chat)
        voice.fixture = true
        voice.begin(held: false)
        for _ in 0..<200 where voice.duration < 0.3 { try await Task.sleep(for: .milliseconds(25)) }
        voice.interrupt()
        #expect(voice.phase == .transcribing)
        for _ in 0..<200 where voice.phase == .transcribing { try await Task.sleep(for: .milliseconds(25)) }
        #expect(voice.phase == .review)
        #expect(!voice.message.isEmpty && !voice.edited)
        voice.words = "  Ask Trips  "
        voice.toggleReplay()
        #expect(voice.playing)
        voice.leave()
        #expect(!voice.playing && voice.edited)
        #expect(VoiceRecorder.draft(for: chat).message == "Ask Trips")
        #expect(VoiceRecorder.draft(for: other).phase == .idle)
        voice.begin(held: true)
        #expect(voice.phase == .review)
        voice.discard()
        #expect(voice.words.isEmpty && voice.levels.isEmpty && voice.phase == .idle)
    }
    #endif
}
