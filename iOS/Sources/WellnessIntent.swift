import Foundation

enum WellnessMetric: String, CaseIterable, Codable, Hashable, Sendable {
    case sleep, workouts, runs, steps, distance, activeEnergy, exercise
    case restingHeart, heart, variability
    case water, calories, protein, carbs, fat, fiber

    static let nutrition: Set<Self> = [.water, .calories, .protein, .carbs, .fat, .fiber]
    static let overview: Set<Self> = [.sleep, .workouts, .steps, .restingHeart]

    var name: String {
        switch self {
        case .activeEnergy: "Active energy"
        case .distance: "Walking + running distance"
        case .restingHeart: "Resting heart rate"
        case .heart: "Heart rate"
        case .variability: "Heart rate variability"
        default: rawValue.capitalized
        }
    }

    func format(_ amount: Double) -> String {
        if self == .sleep || self == .workouts || self == .runs || self == .exercise {
            let minutes = Int(min(max(amount.rounded(), 0), 10_000_000))
            if minutes < 60 { return "\(minutes) min" }
            let rest = minutes % 60
            return "\(minutes / 60)h" + (rest == 0 ? "" : " \(rest)m")
        }
        let unit: String = switch self {
        case .calories, .activeEnergy: " kcal"
        case .water: " mL"
        case .restingHeart, .heart: " bpm"
        case .variability: " ms"
        case .distance: " km"
        case .steps: ""
        default: " g"
        }
        return amount.formatted(.number.precision(.fractionLength(0...(self == .steps ? 0 : 2)))) + unit
    }

    var totalsWeek: Bool { self == .workouts || self == .runs }
}

struct WellnessEntry: Equatable, Sendable {
    let amounts: [WellnessMetric: Double]

    init?(amounts: [WellnessMetric: Double]) {
        guard !amounts.isEmpty, amounts.values.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        self.amounts = amounts
    }

    var summary: String {
        WellnessMetric.allCases.compactMap { metric in
            amounts[metric].map { "\(metric.name) \(metric.format($0))" }
        }.joined(separator: " · ")
    }

    // Parse the entire instruction. No estimated portions, ambiguous dates,
    // extra numbers, negation, or language-model output can become a write.
    init?(_ words: String) {
        guard words.utf8.count <= 300 else { return nil }
        let text = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = text.prefixMatch(of: /^(?:please +)?(?:log|record|add) +(?:(?:my )?(?:meal|lunch|dinner|breakfast|snack|macros|nutrition)[:,]? +)?/) else { return nil }
        var rest = text[start.range.upperBound...]
        var values: [WellnessMetric: Double] = [:]
        while !rest.isEmpty {
            guard let match = rest.prefixMatch(of: /([0-9]{1,5}(?:\.[0-9]{1,2})?) *(?:(ml|milliliters?|l|liters?|fl oz|oz) (?:of )?water|(kcal|calories?|cals?)|(?:g|grams?) *(?:of )?(protein|carbs?|carbohydrates?|fat|fiber))\b/),
                  let number = Double(match.1), number > 0 else { return nil }
            let metric: WellnessMetric
            var value = number
            if let unit = match.2 {
                metric = .water
                if unit.hasPrefix("l") { value *= 1_000 }
                if unit.hasSuffix("oz") { value *= 29.5735295625 }
            } else if match.3 != nil {
                metric = .calories
            } else {
                switch match.4 {
                case "protein": metric = .protein
                case "fat": metric = .fat
                case "fiber": metric = .fiber
                default: metric = .carbs
                }
            }
            guard values[metric] == nil, value <= (metric == .water || metric == .calories ? 10_000 : 1_000) else { return nil }
            values[metric] = value
            rest = rest[match.range.upperBound...]
            if rest.wholeMatch(of: /(?: (?:today|now|to (?:apple )?health))?\.?/) != nil { break }
            guard let separator = rest.prefixMatch(of: /(?: *, *| +)(?:and +)?/),
                  separator.range.upperBound < rest.endIndex else { return nil }
            rest = rest[separator.range.upperBound...]
        }
        guard !values.isEmpty else { return nil }
        amounts = values
    }
}

enum WellnessIntent: Equatable {
    case log(WellnessEntry)
    case clarify
    case read(Set<WellnessMetric>, Period)
    enum Period { case today, yesterday, weeks, plan }

    static func parse(_ words: String) -> Self? {
        guard words.utf8.count <= 2_000, !words.contains(where: \.isNewline) else { return nil }
        let text = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let entry = WellnessEntry(text) { return .log(entry) }
        guard !text.contains(/\b(remind(?:er|ers)?|groceries|shopping list|alarm|calendar|schedule|meeting|reservation|server|website|database|system|code|script|process|cpu|monitoring|battery|plants?|next steps|steps to|step by step|how to|can i fit|find me|place for)\b/) else { return nil }
        guard !text.contains(/\b(running (?:late|out|shoes|store|errands|on|in the background)|ran (?:out|into|tests?|the tests?|the app)|steps (?:for|of)|health (?:insurance|care|department)|training (?:data|model|set|course)|water (?:bill|leak|bottle|filter|the)|sleep mode)\b/) else { return nil }
        let logging = text.contains(/^(?:please )?(?:log|record|track|i ate|i drank)\b/) ||
            text.contains(/^(?:please )?(?:add|save) .*?(?:[0-9]|to (?:apple )?health)/)
        let personal = text.contains(/\b(my|i|me|mine|i’ve|i've)\b/)
        let comparison = text.contains(/\b(trends?|compare|weekly|vs|versus|yesterday|today|last night|this week|last week|this morning|how much|how many)\b/)
        let explicitHealth = text.contains(/\b(apple health|healthkit|my health|health trends?|fitness plan|workout plan|sleep plan|health overview|health summary)\b/)
        guard logging || personal || comparison || explicitHealth else { return nil }
        var requested: Set<WellnessMetric> = []
        if text.contains(/\b(sleep|asleep|slept|bedtime|rested)\b/) { requested.insert(.sleep) }
        if text.contains(/\b(workouts?|training|work out|worked out)\b/) { requested.insert(.workouts) }
        if text.contains(/\b(runs|running|my run|last run|went for a run|pace|ran)\b/) { requested.insert(.runs) }
        if text.contains(/\b(steps|step count)\b/) { requested.insert(.steps) }
        if text.contains(/\b(distance|how far)\b/), text.contains(/\b(walk\w*|health|my distance)\b/) { requested.insert(.distance) }
        if text.contains(/\b(active (energy|calories)|calories burned|burned|burn|move ring)\b/) { requested.insert(.activeEnergy) }
        if text.contains(/\b(exercise|exercised)\b/) { requested.insert(.exercise) }
        if text.contains(/\b(hrv|heart rate variability)\b/) { requested.insert(.variability) }
        if text.contains(/\b(resting heart|resting pulse|rhr)\b/) { requested.insert(.restingHeart) }
        if text.contains(/\b(heart|pulse|bpm)\b/), requested.isDisjoint(with: [.variability, .restingHeart]) { requested.insert(.heart) }
        if text.contains(/\b(water|hydration|hydrate|drank)\b/) { requested.insert(.water) }
        if text.contains(/\b(calories?|kcal|cals?)\b/), !requested.contains(.activeEnergy) { requested.insert(.calories) }
        if text.contains(/\bprotein\b/) { requested.insert(.protein) }
        if text.contains(/\b(carbs?|carbohydrates?)\b/) { requested.insert(.carbs) }
        if text.contains(/\bfats?\b/) { requested.insert(.fat) }
        if text.contains(/\bfiber\b/) { requested.insert(.fiber) }
        if text.contains(/\bmacros?\b/) { requested.formUnion([.protein, .carbs, .fat]) }
        if text.contains(/\b(nutrition|diet)\b/) || (logging && text.contains(/\b(meals?|lunch|dinner|breakfast|snack|food|ate)\b/)) { requested.formUnion(WellnessMetric.nutrition.subtracting([.water])) }
        let health = text.contains(/\b(health|fitness|wellness|healthkit|recovery)\b/)
        guard health || !requested.isEmpty else { return nil }
        if logging { return .clarify }
        if !explicitHealth {
            guard requested.count > 0 || (personal && health) else { return nil }
            let strong = text.contains(/\b(workouts?|training|slept|sleep|heart rate|bpm|hrv|rhr|steps|step count|calories|macros|hydration|nutrition|exercise|runs|running|pace|ran|last run|my run|fitness|recovery|walking distance|my distance)\b/)
            let recorded = text.contains(/\b(logged|recorded|tracking|consumed|drank|intake|eaten|had|averaged|trends?|compare|stats|summary|show|check)\b/)
            guard (strong && (personal || comparison)) || recorded || (personal && comparison) else { return nil }
            if text.contains(/\b(restaurant|recipe|tonight|dinner|lunch|breakfast|nearby|send|tell|email|buy|order|shopping|write|draft|book|translate)\b/), !recorded { return nil }
        }
        if requested.isEmpty { requested = WellnessMetric.overview }
        if text.contains(/\b(plan|routine|improve|next week|suggest|focus|better|advice|recommend\w*)\b/) { return .read(requested, .plan) }
        if text.contains(/\b(compare|weeks?|weekly|trend\w*|versus|vs|patterns?)\b/) { return .read(requested, .weeks) }
        if text.contains(/\byesterday\b/) { return .read(requested, .yesterday) }
        if text.contains(/\b(today|last night|so far|this morning)\b/) { return .read(requested, .today) }
        return .read(requested, .weeks)
    }
}
