import HermesBotUI
import SwiftUI

/// A short, fictional trip. Only the sample presentation owns this state.
/// No client, saved drafts, credentials, system actions or background jobs.
@MainActor @Observable
final class SampleCrew {
    enum Chat: String, Hashable, Identifiable {
        case trips = "Trips", inbox = "Inbox", hermie = "Hermie", packing = "Packing for Lisbon"
        var id: Self { self }

        var face: AvatarLook {
            switch self {
            case .trips: .init(shape: .wedge, color: .orange)
            case .inbox: .init(shape: .tablet, color: .violet)
            case .hermie, .packing: .main
            }
        }
    }

    enum Stay: Equatable {
        case deciding, asking, confirmed, skipped

        var summary: String {
            switch self {
            case .deciding: "Check-in closes before you land"
            case .asking: "Waiting for Hotel Alma"
            case .confirmed: "Key ready · Code 4829"
            case .skipped: "Call Hotel Alma before 9 PM"
            }
        }
    }

    enum Line: Equatable {
        case me(String), reply(String), handoff, choice, trip
    }

    private(set) var stay = Stay.deciding
    private(set) var messages: [Chat: [Line]] = [
        .trips: [.me("Our flight’s two hours late. Will we make check-in?"),
                 .reply("You land in Lisbon at 9:20 PM. Hotel Alma’s front desk closes at 9."),
                 .handoff, .reply("Inbox drafted a note asking the hotel to leave a key for you."), .choice],
        .inbox: [.reply("I found your Hotel Alma reservation. Trips asked me to draft a note for late check-in."),
                 .reply(SampleCrew.note)],
        .hermie: [.reply("I’m keeping an eye on Lisbon’s weather. Your morning forecast is in Spaces.")],
        .packing: [.me("What should I pack for Lisbon?"),
                   .reply("Take comfortable shoes for the cobblestones, sunglasses and a light jacket for the evening breeze.")]
    ]
    static let note = "We’ll arrive around 10 PM. Could you leave a key in the lockbox and send us the code?"
    var drafts: [Chat: String] = [:]
    var morningForecast = true {
        didSet {
            guard morningForecast != oldValue else { return }
            messages[.hermie]?.append(.reply(morningForecast
                ? "Your 7 AM forecast is back on."
                : "I paused the morning forecast. You can still check the weather in Spaces."))
        }
    }
    var read: Set<Chat> = []

    func decide(send: Bool) {
        guard stay == .deciding else { return }
        messages[.trips]?.append(.me(send ? "Send the note" : "Not now"))
        if send {
            stay = .asking
        } else {
            stay = .skipped
            messages[.trips]?.append(contentsOf: [.reply("I’ll leave it to you. Call Hotel Alma before the desk closes at 9 PM."), .trip])
            messages[.inbox]?.append(.reply("I kept the note as a draft."))
        }
    }

    func confirm() {
        guard stay == .asking else { return }
        stay = .confirmed
        messages[.trips]?.append(contentsOf: [.reply("You’re all set. The key will be in the lobby lockbox. I saved the code in your Lisbon Space."), .trip])
        messages[.inbox]?.append(.reply("Hotel Alma confirmed your late check-in. The lockbox code is 4829."))
        read.remove(.inbox)
    }

    func preview(_ chat: Chat) -> String {
        if chat == .trips { return stay == .deciding ? "You land at 9:20 PM. Hotel Alma’s front desk closes at 9." : stay.summary }
        if chat == .inbox && stay == .deciding { return "Your note to Hotel Alma is ready for review." }
        for line in messages[chat, default: []].reversed() {
            if case .reply(let words) = line { return words }
        }
        return ""
    }

    func suggestion(_ chat: Chat) -> String {
        switch chat {
        case .trips: "What’s the plan tomorrow?"
        case .inbox: "What did the hotel say?"
        case .hermie: "Will it rain tomorrow?"
        case .packing: "What about the evening?"
        }
    }

    func ask(_ chat: Chat, words: String) {
        let question = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        drafts[chat] = ""
        messages[chat, default: []].append(contentsOf: [.me(question), .reply(answer(question.lowercased()))])
    }

    /// Only the two explicit decision buttons can change the story.
    private func answer(_ words: String) -> String {
        func mentions(_ topics: String...) -> Bool { topics.contains { words.contains($0) } }
        if mentions("hotel", "code", "key", "check-in", "check in", "note", "send", "reservation", "email") {
            switch stay {
            case .deciding: return "The note is ready. You can decide whether to send it in Trips."
            case .asking: return "Inbox is waiting for Hotel Alma to reply."
            case .confirmed: return "Hotel Alma left the key in the lobby lockbox. Use code 4829."
            case .skipped: return "The note stayed in drafts. Call Hotel Alma before 9 PM for late check-in."
            }
        }
        if mentions("routine", "every morning", "7 am") {
            return morningForecast ? "The sample forecast runs at 7 AM. Open the weather Space to pause it." : "The morning forecast is paused. Open the weather Space to turn it back on."
        }
        if mentions("weather", "rain", "sunny", "forecast", "temperature") {
            return "Tomorrow looks sunny with a high of 72°F. It’ll cool down to 59° in the evening."
        }
        if mentions("flight", "land", "delay", "arrival") { return "Your new arrival time is 9:20 PM in Lisbon." }
        if mentions("pack", "wear", "evening", "jacket") { return "Bring a light jacket. It gets breezy by the river after sunset." }
        if mentions("tomorrow", "train", "sintra", "plan") {
            return "Breakfast at 8:30, then the 10:15 train from Rossio to Sintra. You’ll have the afternoon for the gardens."
        }
        if mentions("connect", "setup", "set up") { return "Close the sample to use Hermie with your own Hermes server." }
        return "I’m a sample bot. Try asking about the hotel, tomorrow’s plans or the weather in Lisbon."
    }
}

struct SampleFaces: View {
    var body: some View {
        HStack(spacing: -4) {
            BotAvatar(SampleCrew.Chat.trips.face, size: 25)
            BotAvatar(SampleCrew.Chat.inbox.face, size: 25)
        }.accessibilityHidden(true)
    }
}
