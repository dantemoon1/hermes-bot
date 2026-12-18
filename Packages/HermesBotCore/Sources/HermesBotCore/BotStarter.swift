import Foundation
import HermesBotUI
import HermesKit

/// A starting point for a new profile. Only its stable key travels with the
/// face. Ideas are local, editable requests, never jobs or grants of access.
public enum BotStarter: String, CaseIterable, Sendable, Identifiable {
    case trips, books, daily, health, home
    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }

    public var look: AvatarLook {
        switch self {
        case .trips: .init(shape: .wedge, color: .orange)
        case .books: .init(shape: .tablet, color: .violet)
        case .daily: .init(shape: .sparkle, color: .blue)
        case .health: .init(shape: .heart, color: .pink)
        case .home: .init(shape: .house, color: .green)
        }
    }

    public var summary: String {
        switch self {
        case .trips: "Travel plans and local weather"
        case .books: "Reading progress and next picks"
        case .daily: "Your calendar and morning brief"
        case .health: "Sleep and workout trends"
        case .home: "Groceries and reminders"
        }
    }

    public var personality: String {
        switch self {
        case .trips: "Plan trips with me. Keep times local, flag tight connections and suggest a backup. Ask before booking or changing anything."
        case .books: "Be my reading companion. Keep track of where I left off, avoid spoilers and tell me why I might like your next pick."
        case .daily: "Help me start the day. Lead with what needs a decision, flag calendar conflicts and leave room for breaks."
        case .health: "Help me track sleep and exercise at my own pace. Use only the numbers I share or connect, and point out patterns without diagnosing."
        case .home: "Help me keep the household running. Group groceries by aisle, combine duplicates and ask before placing orders."
        }
    }

    public var space: (title: String, text: String) {
        switch self {
        case .trips: ("Trip planner", "Make a Space for my next trip with the itinerary and destination weather. Ask me for any missing dates or places.")
        case .books: ("Reading list", "Make a Space for the books I’m reading, my progress and what I want to read next. Ask me which books to add.")
        case .daily: ("Daily agenda", "Make a Space with today’s calendar, my top three priorities and the next free hour. Ask me for anything you can’t see.")
        case .health: ("Sleep and workouts", "Make a Space comparing my sleep and workouts with last week. Leave missing days blank and ask me for the data you need.")
        case .home: ("Shopping list", "Make a shopping list Space for my household, grouped by aisle. Ask me what to put on it.")
        }
    }

    public var routine: (title: String, text: String) {
        switch self {
        case .trips: ("Departure reminder", "Remind me here the day before each trip with the weather and what to pack. Ask me for my plans and a time first.")
        case .books: ("Reading check-in", "Every Sunday at 5 pm, ask me here how far I got in each book and what I’d like to read next.")
        case .daily: ("Morning brief", "Every weekday at 8 am, send me a short plan here with my first appointment, any conflicts and time for focused work.")
        case .health: ("Weekly recap", "Every Sunday at 6 pm, summarize my sleep and workouts here. Use only the records I’ve shared or connected.")
        case .home: ("Shopping reminder", "Every Friday at 5 pm, remind me here to check what we need before I go shopping.")
        }
    }

    public var connection: (title: String, text: String) {
        switch self {
        case .trips: ("Trip emails", "Can you use booking emails to help plan my trips? Tell me what’s available and how to connect my inbox. Don’t read any emails yet.")
        case .books: ("Reading history", "How can I bring my reading history here? Tell me which services or exports you support.")
        case .daily: ("Calendars", "Which calendars can you work with? Help me choose how to connect mine before reading any events.")
        case .health: ("Fitness data", "What sleep and workout data can I share here? Walk me through my options before accessing any records.")
        case .home: ("Reminders", "Which reminder apps can you work with? Help me choose how to connect one before reading any lists.")
        }
    }

    public func suggestedName(in bots: [Bot]) -> String {
        let taken = Set(bots.map { $0.title.lowercased() })
        var suggestion = title
        var count = 1
        while taken.contains(suggestion.lowercased()) {
            count += 1
            suggestion = "\(title) \(count)"
        }
        return suggestion
    }
}

extension Bot {
    public var starter: BotStarter? {
        guard !isDefault, let key = uiMeta["hermes-bot"]?["starter"]?.stringValue else { return nil }
        return BotStarter(rawValue: key)
    }
}

extension BotStarter {
    /// The exact fields reviewed by the person, including intentional blanks.
    public struct Profile: Equatable, Sendable {
        let starter: BotStarter
        let about: String
        let personality: String
    }
}

/// Shared by the phone sheet and the Mac dialog. An interrupted save always
/// returns to this same draft, with the profile id held until it is resolved.
@MainActor @Observable
public final class NewBotDraft {
    public let starter: BotStarter?
    public var name: String
    public var look: AvatarLook
    public var about: String
    public var personality: String
    public private(set) var busy = false
    public private(set) var problem: String?
    private var pending: Bot.ID?
    private var confirmed = true
    private var created: Bot.ID?

    public init(_ starter: BotStarter?, among bots: [Bot]) {
        self.starter = starter
        name = starter?.suggestedName(in: bots) ?? ""
        look = starter?.look ?? AvatarLook(seed: UUID().uuidString)
        about = starter?.summary ?? ""
        personality = starter?.personality ?? ""
    }

    public var locked: Bool { busy || pending != nil || created != nil }
    public var button: String {
        if created != nil { return "Open bot" }
        if busy { return pending != nil && confirmed ? "Saving…" : "Creating…" }
        return pending == nil ? "Create" : "Try Again"
    }
    public func canFinish(in roster: RosterModel) -> Bool {
        !busy && !roster.isMakingBot && (created != nil || !roster.cannotMakeBots) &&
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func finish(in roster: RosterModel) async -> Bot.ID? {
        guard canFinish(in: roster) else { return nil }
        if let created {
            guard roster.bots.contains(where: { $0.id == created }) else {
                problem = "This bot is no longer available."
                return nil
            }
            roster.selectedID = created
            return created
        }
        busy = true
        defer { busy = false }
        problem = nil
        let profile = starter.map { BotStarter.Profile(starter: $0,
            about: about.trimmingCharacters(in: .whitespacesAndNewlines),
            personality: personality.trimmingCharacters(in: .whitespacesAndNewlines)) }
        switch await roster.createBot(named: name, look: look, finishing: pending, isConfirmed: confirmed, profile: profile) {
        case .made:
            created = roster.selectedID
            return created
        case .madeWithoutStarter(let id):
            created = id
            problem = "Your bot was created, but its description and personality couldn’t be verified. Check them in bot details."
        case .failed(let why):
            pending = nil
            confirmed = true
            problem = why.isEmpty ? nil : why
        case .madeButUnnamed(let id, let why):
            pending = id
            confirmed = true
            problem = why
        case .unconfirmed(let id, let why):
            pending = id
            confirmed = false
            problem = why
        }
        return nil
    }
}

extension BotStarter {
    public var symbol: String {
        switch self {
        case .trips: "airplane"
        case .books: "book"
        case .daily: "sun.max"
        case .health: "heart"
        case .home: "cart"
        }
    }

    private var spaceName: String {
        switch self {
        case .trips: "trip"
        case .health: "health"
        default: space.title.lowercased()
        }
    }

    public var ideas: [(icon: String, label: String, action: ChatModel.StarterIdea)] {
        [("square.stack", "Make a \(spaceName) Space", .space),
         ("clock", "Set up a \(routine.title.lowercased())", .routine),
         ("link", "Ask about \(connection.title.lowercased())", .connection)]
    }
}
