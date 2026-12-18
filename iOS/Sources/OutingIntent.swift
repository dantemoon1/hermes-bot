import Foundation

/// Parse the entire submission. No extraction from quoted text, previous
/// messages or generated replies. The caller establishes authorship.
enum OutingIntent: Equatable {
    enum Origin: Equatable { case here, meeting, place(String) }
    enum Mode: Equatable { case walking, driving }
    enum Day: Equatable { case next, today, tomorrow }
    case nearby(String, Origin)
    case destination(String, travel: Mode?, fromHere: Bool = false)
    case reminder(title: String, place: String, leaving: Bool)
    case timer(seconds: Int)
    case alarm(hour: Int, minute: Int, day: Day)
    case clarifyTime

    static func parse(_ words: String) -> Self? {
        var coffee: CoffeeSearch?
        return parse(words, coffee: &coffee)
    }

    static func parse(_ words: String, coffee: inout CoffeeSearch?) -> Self? {
        coffee = nil
        guard words.utf8.count <= 256, !words.contains(where: \.isNewline) else { return nil }
        var text = words.trimmingCharacters(in: .whitespaces)[...]
        let question = text.last == "?"
        if let last = text.last, ".?!".contains(last) { text.removeLast() }
        if let ending = text.firstMatch(of: /(?i),? please\z/) { text = text[..<ending.range.lowerBound] }
        if let please = text.prefixMatch(of: /(?i)please,?[ ]/) { text = text[please.range.upperBound...] }
        let addressed = text.prefixMatch(of: /(?i)(?:can|could|would|will) you (?:please )?/)
        if let addressed { text = text[addressed.range.upperBound...] }
        if !question || addressed != nil {
            if let clock = clock(text) { return clock }
            if let match = text.wholeMatch(of: /(?i)remind me to (.+?) when I (leave|arrive at|get to|reach) (.+)/),
               match.1.wholeMatch(of: /[\p{L}\p{N}][\p{L}\p{N} '’\-]{0,80}/) != nil,
               !match.1.contains(/(?i)\b(if|unless|when|and|or|then|every|except|tomorrow|today|after|before)\b/),
               validPlace(match.3) {
                return .reminder(title: String(match.1), place: String(match.3), leaving: match.2.lowercased() == "leave")
            }
        }

        if let match = text.wholeMatch(of: /(?i)(?:(?:give|get|show)(?: me)? )?(?:(walking|driving) )?directions to (.+)/),
           validPlace(match.2) {
            let mode: Mode? = match.1.map { $0.lowercased() == "walking" ? .walking : .driving }
            return .destination(String(match.2), travel: mode)
        }
        if let match = text.wholeMatch(of: /(?i)(?:navigate to|map of|show me a map of|take me to) (.+)/),
           validPlace(match.1) {
            return .destination(String(match.1), travel: nil)
        }
        if let match = text.wholeMatch(of: /(?i)(?:how long (?:will it take |does it take )?(?:to )?(?:(walk|drive|get) )?to|travel time to|eta to) (.+)/),
           validPlace(match.2) {
            return .destination(String(match.2), travel: match.1?.lowercased() == "walk" ? .walking : .driving, fromHere: true)
        }
        let filter = text.firstMatch(of: /(?i),? (skip chains|no chains|skip starbucks|no starbucks)\z/)
        if let filter { text = text[..<filter.range.lowerBound] }
        let recommendation = text.prefixMatch(of: /(?i)(?:(?:recommend|suggest|pick)(?: me)?|where (?:should I|would I like to) (?:get|grab|have|go for))\x20/)
        if let recommendation { text = text[recommendation.range.upperBound...] }
        let forMe = text.firstMatch(of: /(?i) for me\z/)
        if let forMe { text = text[..<forMe.range.lowerBound] }
        let search = #/
            (?i)
            (?:(?:find|show|get|where\x20can\x20I\x20(?:find|get)|where\x20is|where['’]s|what['’]s|are\x20there)(?:\x20me)?\x20)?
            (?:(?:some|any|a|the)\x20)?
            (?:(good|best|cute|cozy|cosy|charming)\x20)?
            (?:(nearby|nearest|closest)\x20)?
            (coffee(?:\x20shops?)?|cafés?|cafes?|restaurants?|pizza|lunch|breakfast|dinner|parks?|pharmacy|pharmacies|
             groceries|grocery\x20stores?|supermarkets?|hotels?|parking|gas\x20stations?|bookstores?|bakeries|bakery|atms?|hospitals?|bars?)
            (?:\x20(nearby|around\x20here|around\x20me|near\x20(.+)|close\x20to\x20(.+)))?
        /#
        guard let match = text.wholeMatch(of: search),
              match.2 != nil || match.4 != nil || recommendation != nil else { return nil }
        let query = String(match.3)
        let origin: Origin
        if let anchor = match.5 ?? match.6 {
            switch anchor.lowercased() {
            case "me", "here", "my location": origin = .here
            case "my next meeting", "next meeting", "my next appointment", "my next event": origin = .meeting
            default:
                guard validPlace(anchor) else { return nil }
                origin = .place(String(anchor))
            }
        } else { origin = .here }

        let visual = match.1?.contains(/(?i)^(cute|cozy|cosy|charming)$/) == true
        if query.contains(/(?i)^(coffee|caf[ée])/) {
            if let filter {
                coffee = .filter(filter.1.lowercased().contains("starbucks") ? .avoid("Starbucks") : .fewerChains)
            } else if match.2 == nil || match.2?.lowercased() == "nearby" {
                if visual { coffee = .atmosphere }
                else { coffee = recommendation != nil || forMe != nil || match.1 != nil ? .recommend : .nearby }
            }
        } else if visual || filter != nil || recommendation != nil || forMe != nil {
            return nil
        }
        return .nearby(query, origin)
    }

    private static func validPlace(_ place: Substring) -> Bool {
        place.wholeMatch(of: /[\p{L}\p{N}][\p{L}\p{M}\p{N} .,‘’'&\-]{0,100}/) != nil
            && !place.contains(/(?i)\b(and|then|or|if|unless|every|except|but|when|my|from|tomorrow|today|after|before)\b/)
            && !place.contains(". ")
    }

    private static let spokenDuration = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
                                         "seven": 7, "eight": 8, "nine": 9, "ten": 10, "fifteen": 15,
                                         "twenty": 20, "thirty": 30]

    private static func clock(_ text: Substring) -> Self? {
        let duration = /(?i)(?:set|start)(?: a| an)? (timer for )?([0-9]{1,5}|one|two|three|four|five|six|seven|eight|nine|ten|fifteen|twenty|thirty)[ \-]?(hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)( timer)?/
        if let match = text.wholeMatch(of: duration),
           (match.1 == nil) != (match.4 == nil),
           let value = Int(match.2) ?? spokenDuration[match.2.lowercased()] {
            let scale = match.3.lowercased().first
            let seconds = value * (scale == "h" ? 3600 : scale == "m" ? 60 : 1)
            guard (1...86400).contains(seconds) else { return nil }
            return .timer(seconds: seconds)
        }
        let pattern = /(?i)(?:set (?:an? |my )?alarm|wake me(?: up)?)(?: (today|tomorrow))? (?:at |for )?([0-9]{1,2})(?::([0-9]{2}))?(?: ?(am|pm))?(?: (today|tomorrow))?/
        guard let match = text.wholeMatch(of: pattern), match.1 == nil || match.5 == nil,
              var hour = Int(match.2) else { return nil }
        let minute = Int(match.3 ?? "0") ?? 0
        guard hour <= 23, minute <= 59 else { return .clarifyTime }
        if let suffix = match.4 {
            guard (1...12).contains(hour) else { return .clarifyTime }
            hour = hour % 12 + (suffix.lowercased() == "pm" ? 12 : 0)
        } else if match.3 == nil || ((1...12).contains(hour) && !match.2.hasPrefix("0")) {
            return .clarifyTime
        }
        let day = (match.1 ?? match.5)?.lowercased()
        return .alarm(hour: hour, minute: minute, day: day == "tomorrow" ? .tomorrow : day == "today" ? .today : .next)
    }

    /// Resolve once, before asking for permission. Strict matching and both
    /// repeated-time policies reject missing or ambiguous civil times.
    func alarmDate(now: Date, calendar: Calendar) -> Date? {
        guard case let .alarm(hour, minute, day) = self,
              let today = calendar.dateInterval(of: .day, for: now) else { return nil }
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let passed = (hour, minute) <= (parts.hour ?? 0, parts.minute ?? 0)
        if day == .today && passed { return nil }
        let start = day == .tomorrow || (day == .next && passed) ? today.end : today.start
        let target = DateComponents(hour: hour, minute: minute, second: 0)
        func date(_ policy: Calendar.RepeatedTimePolicy) -> Date? {
            calendar.nextDate(after: start.addingTimeInterval(-1), matching: target, matchingPolicy: .strict,
                              repeatedTimePolicy: policy, direction: .forward)
        }
        guard let fire = date(.first), fire == date(.last), calendar.isDate(fire, inSameDayAs: start),
              fire > now else { return nil }
        return fire
    }
}
