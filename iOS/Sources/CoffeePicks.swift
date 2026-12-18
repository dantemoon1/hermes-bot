import HermesBotCore
import MapKit

/// Geographic requests keep distance order. Only a request for a recommendation
/// consults the bot, and an explicit filter always wins for this search.
enum CoffeeSearch: Equatable {
    case nearby, recommend, atmosphere, filter(CoffeePreference)

    var usesBot: Bool { self == .recommend || self == .atmosphere }
}

@MainActor
struct CoffeePicks {
    let places: [OutingPlace]
    let summary: String?
    private let matchCount: Int
    private let preference: CoffeePreference?

    /// MapKit results are in distance order. Compare only evidence from
    /// the returned places. Never search for a name supplied by the model.
    init(_ candidates: [OutingPlace], preference: CoffeePreference?, explicitFilter: Bool = false) {
        self.preference = preference
        var names = Set<String>()
        let cafes = candidates.filter { place in
            let name = Self.key(place.name)
            let category = place.item?.pointOfInterestCategory
            let explicit = name.contains(/\b(cafe|coffee|espresso|roasters?|roastery)\b/)
            let bakery = preference == .bakery && category == .bakery
            guard !name.isEmpty, category == .cafe || bakery || explicit || Self.chain(name) else { return false }
            return names.insert(name).inserted
        }
        let ranked = cafes.isEmpty ? candidates : cafes
        var matching = [OutingPlace]()
        var others = [OutingPlace]()
        var reason: String?
        for place in ranked {
            let name = Self.key(place.name)
            let matches: Bool
            switch preference {
            case .favorite(let business):
                matches = name == Self.key(business)
                if matches { reason = "I put \(place.name) first." }
            case .avoid(let business):
                matches = !Self.matches(name, business)
            case .fewerChains:
                matches = !Self.chain(name)
            case .roaster:
                matches = name.contains(/\b(roasters?|roastery|roasting)\b/)
                reason = "I looked for roasters first."
            case .bakery:
                matches = place.item?.pointOfInterestCategory == .bakery || name.contains(/\b(bakery|bakeshop|boulangerie)\b/)
                reason = "I looked for bakeries first."
            case nil:
                matches = false
            }
            if matches { matching.append(place) } else { others.append(place) }
        }
        matchCount = matching.count
        let avoiding = switch preference { case .avoid, .fewerChains: true; default: false }
        if avoiding && (!matching.isEmpty || explicitFilter) {
            places = Array(matching.prefix(3))
            if others.isEmpty {
                summary = nil
            } else if preference == .fewerChains {
                summary = "I skipped familiar chains."
            } else {
                summary = others.count == 1 ? "I skipped \(others[0].name)." : "I skipped a place from your chat."
            }
        } else {
            places = Array((matching + others).prefix(3))
            if preference != nil && matching.isEmpty {
                summary = "No match for that preference. These are the closest results."
            } else if cafes.isEmpty {
                summary = "These are the closest results from Maps."
            } else {
                summary = reason
            }
        }
    }

    /// Compare only complete, rounded walking estimates on this shortlist.
    /// Keep the original recommendation even if a different pin is selected.
    func reply(for pins: [OutingPlace], atmosphere: Bool) -> String? {
        if atmosphere {
            let extra = preference == .fewerChains && matchCount > 0 && summary != nil ? " I skipped familiar chains." : ""
            return "I can’t tell what these cafés look like inside." + extra + " Tap a café to see if Maps has photos."
        }
        guard let first = pins.first, matchCount > 0 else { return summary }
        if case .favorite = preference { return "I’d go with \(first.name). It matches the name from your chat." }
        let minutes = pins.compactMap(\.walkMinutes)
        guard minutes.count == pins.count, let best = minutes.min(), pins.count > 1 else { return summary }
        if preference == .roaster || preference == .bakery {
            let kind = preference == .roaster ? "roaster" : "bakery"
            let preferred = minutes.prefix(matchCount)
            guard let shortest = preferred.min(), let winner = preferred.firstIndex(of: shortest),
                  preferred.filter({ $0 == shortest }).count == 1 else { return summary }
            let name = pins[winner].name
            if shortest == best {
                if minutes.filter({ $0 == best }).count == 1 {
                    return "I’d try \(name). It’s a \(kind) and the shortest walk."
                }
                return "I’d try \(name) for a \(kind) within a \(best)-minute walk."
            }
            if let index = minutes.firstIndex(of: best), shortest - best <= 5 {
                let extra = shortest - best == 1 ? "a minute" : "\(shortest - best) minutes"
                return "I’d try \(name). It’s the closest \(kind) on the list, just \(extra) farther than \(pins[index].name)."
            }
        } else if let summary {
            let closest = pins.filter { $0.walkMinutes == best }
            if closest.count == 2 {
                return "\(closest[0].name) and \(closest[1].name) are both a \(best)-minute walk. \(summary)"
            }
            if closest.count == 1 { return "\(summary) I’d start with \(closest[0].name) for the shortest walk." }
        }
        return summary
    }

    private static func key(_ value: String) -> String {
        let folded = value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return folded.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private static func matches(_ name: String, _ business: String) -> Bool {
        let key = key(business)
        return !key.isEmpty && (name == key || name.hasPrefix(key + " "))
    }

    // An exclusion heuristic, never evidence that another shop is independent.
    private static func chain(_ name: String) -> Bool {
        ["starbucks", "dunkin", "costa coffee", "tim hortons", "peet s coffee", "blue bottle coffee",
         "caffe nero", "cotti coffee", "caribou coffee", "mccafe", "pret a manger", "joe the juice",
         "philz coffee", "la colombe", "dutch bros"].contains { matches(name, $0) }
    }
}
