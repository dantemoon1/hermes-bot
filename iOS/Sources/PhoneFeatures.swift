import HermesKit
import HermesBotCore
import HermesBotUI
import SwiftUI

extension DeviceConnections {
    var phone: PhoneFeatures? { companion as? PhoneFeatures }
}

@MainActor final class PhoneFeatures: DeviceCompanion {
    let mac: MacLink
    let health: WellnessCenter
    let outings: OutingCenter
    let sample: Bool
    private weak var sources: DeviceConnections?

    init(sources: DeviceConnections, roster: RosterModel, sample: Bool) {
        mac = roster.macLink
        self.sources = sources
        self.sample = sample
        health = WellnessCenter(sample: sample)
        outings = OutingCenter(sample: sample)
        let current: @MainActor () -> Bool = { [weak sources, weak roster] in
            guard let sources, let roster else { return false }
            return sources.active && roster.deviceConnections === sources && roster.phase == .loaded
        }
        let scope = sources.scopeKey
        outings.scope = scope
        health.scope = scope
        outings.valid = current
        health.valid = current
        outings.sources = sources
    }

    func refresh() {
        health.refresh()
        outings.refresh()
    }

    func cancelAll() {
        health.cancelAll()
        outings.cancelAll()
    }

    private var usesNativePhoneTool: Bool { !sample && sources?.phoneToolEnabled == true }

    func handles(_ words: String) -> Bool {
        if usesNativePhoneTool {
            return OutingCenter.matchesClock(words)
        }
        return OutingCenter.matches(words) || WellnessCenter.matches(words)
    }

    func begin(_ words: String, guide: Bool, coffeeAdvice: @escaping CoffeeAdvice) -> (any DeviceCard)? {
        if guide { return PhoneAnswer.guide }
        if usesNativePhoneTool {
            if OutingCenter.matchesClock(words) { return PhoneAnswer.outing(outings.begin(words, advice: coffeeAdvice)) }
            return nil
        }
        if OutingCenter.matches(words) { return PhoneAnswer.outing(outings.begin(words, advice: coffeeAdvice)) }
        if WellnessCenter.matches(words) { return PhoneAnswer.health(health.begin(words)) }
        return nil
    }
}

enum PhoneAnswer: DeviceCard {
    case guide
    case outing(OutingRequest)
    case health(WellnessRequest)
}

struct PhoneAnswerView: View {
    let words: String
    let answer: PhoneAnswer
    let color: AvatarColor
    let sample: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: words)
                .font(.system(size: 17)).foregroundStyle(color.words(scheme))
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(color.fill(scheme), in: RoundedRectangle(cornerRadius: 20))
                .bubbleWidth(.trailing).padding(.leading, 56)
            VStack(alignment: .leading, spacing: 6) {
                if sample { Text("Sample data").font(.footnote).foregroundStyle(theme.secondaryText) }
                switch answer {
                case .guide:
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Open [This \(Device.name)](hermie://device) to connect your calendar, reminders and contacts, find nearby places or set alarms.")
                        Text("With [Health](hermie://health), you can compare runs, check sleep or log a meal. See your week in [Spaces](hermie://spaces).")
                        Text("You can also [make a bot](hermie://new-bot), manage [routines](hermie://routines) or open [Settings](hermie://settings).")
                    }
                    .tint(theme.unread).padding(14)
                    .background(theme.bubble, in: .rect(cornerRadius: 20))
                case .outing(let request): OutingCard(request: request)
                case .health(let request): WellnessCard(request: request)
                }
            }
            .bubbleWidth()
        }
    }
}

// Intentionally absent from CFBundleURLTypes. Only a tap in a Bot Chat
// may navigate, and there is no URL spelling for grants, reads or writes.
enum PhoneDestination: String, CaseIterable, Identifiable {
    case device, health, spaces, settings, routines
    case newBot = "new-bot"
    var id: String { rawValue }
    init?(url: URL) {
        guard let match = Self.allCases.first(where: { "hermie://" + $0.rawValue == url.absoluteString }) else { return nil }
        self = match
    }
}

struct PhoneSheet: View {
    let destination: PhoneDestination
    let roster: RosterModel
    let bot: Bot
    let navigate: (Bot.ID) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var problem: String?

    var body: some View {
        switch destination {
        case .settings: SettingsScreen(roster: roster)
        case .newBot: NewBotScreen(roster: roster, made: navigate)
        case .spaces:
            SpacesSheet(roster: roster) { route in
                if case .bot(let id) = route { navigate(id) }
            }
        default:
            NavigationStack {
                Group {
                    if destination == .routines {
                        VStack {
                            RoutineRows(bot: bot, roster: roster, theme: Theme(scheme), load: roster.loadCount,
                                        problem: $problem)
                            if let problem { Text(problem).font(.footnote) }
                            Spacer()
                        }
                        .navigationTitle("Routines")
                        .environment(\.isWide, false)
                    } else if let sources = roster.deviceConnections, let phone = sources.phone {
                        if destination == .health { WellnessSettings(center: phone.health) }
                        else { PhoneSettings(connections: sources, phone: phone) }
                    } else {
                        ContentUnavailableView("Device connections unavailable", systemImage: "iphone")
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
@MainActor final class ExampleSources: DeviceSourceStore {
    private var reminders = [String: String]()
    func permission(_ source: DeviceConnections.Source) -> DeviceConnections.Permission { .allowed }
    func request(_ source: DeviceConnections.Source) async {}
    func perform(_ action: DeviceAction, valid: @escaping @MainActor () -> Bool) async -> DeviceOutcome {
        guard valid() else { return .unavailable }
        switch action {
        case .events: return .answer("Team lunch at noon.")
        case .contact(_, let field): return .answer(field == .email ? "sam@example.invalid" : "555-0100")
        case .availability: return .answer("You’re free from 5 to 6 PM.")
        case .reminders: return .answer((["Coffee"] + reminders.values.sorted()).joined(separator: "\n"))
        case .addReminder(let title, let list):
            let id = UUID().uuidString
            reminders[id] = title
            return .added(list: list ?? "Reminders", token: id)
        }
    }
    func undo(_ token: String, valid: @escaping @MainActor () -> Bool) async -> Bool {
        valid() && reminders.removeValue(forKey: token) != nil
    }
}
#endif
