import Foundation

extension DeviceAction {
    /// Call only with the person's original typed message. Matching the entire
    /// message cannot establish its origin (e.g. a share, bot reply or tool call).
    /// Unsupported phrasing stays in chat. Never extract a command from prose.
    public static func requested(by words: String, now: Date = .now, calendar: Calendar = .current) -> DeviceAction? {
        guard words.utf8.count <= 256, !words.contains(where: \.isNewline) else { return nil }
        var text = words.trimmingCharacters(in: CharacterSet(charactersIn: " "))[...]
        let question = text.last == "?"
        if let last = text.last, ".?!".contains(last) { text.removeLast() }
        if let ending = text.firstMatch(of: /(?i),? please\z/) { text = text[..<ending.range.lowerBound] }
        if let please = text.prefixMatch(of: /(?i)please,?[ ]/) { text = text[please.range.upperBound...] }
        let request = text.prefixMatch(of: /(?i)(?:can|could|would|will) you (?:please )?/)
        if let request { text = text[request.range.upperBound...] }

        if let add = text.wholeMatch(of: /(?i)add (.+) to (.+)/) {
            // A bare "Add ...?" may be a suggestion. Only accept a question
            // addressed to us, e.g. "Could you add ...?"
            guard !question || request != nil else { return nil }
            return reminderRequest(title: add.1, target: add.2)
        }

        if let tell = text.prefixMatch(of: /(?i)tell me (?=what|when)/) { text = text[tell.range.upperBound...] }
        let lookup = /(?i)(?:what(?:['’]s| is)|show(?: me)?|find|get(?: me)?) (.+)['’]s (email(?: address)?|phone(?: number)?)/
        if let contact = text.wholeMatch(of: lookup),
           validName(contact.1) {
            return .contact(name: String(contact.1), field: contact.2.lowercased().hasPrefix("email") ? .email : .phone)
        }
        if text.wholeMatch(of: /(?i)(?:show(?: me)?|list|check|what are) my reminders/) != nil {
            return .reminders(list: nil)
        }
        if let list = text.wholeMatch(of: /(?i)(?:what(?:['’]s| is) on|show(?: me)?|check) (?:my |the )?(.+) list/),
           validList(list.1) {
            return .reminders(list: String(list.1))
        }
        return calendarRequest(text.lowercased().replacingOccurrences(of: "’", with: "'"), now: now, calendar: calendar)
    }

    private static func calendarRequest(_ text: String, now: Date, calendar: Calendar) -> DeviceAction? {
        guard let query = text.wholeMatch(of: /(.+?)(?: (?:for )?(today|tomorrow))?/) else { return nil }
        enum Query { case events, freeTime, beforeDinner }
        let kind: Query
        switch query.1 {
        case "what's on my calendar", "what is on my calendar", "what do i have on my calendar",
             "what's on my schedule", "what is on my schedule", "what's my schedule", "what is my schedule",
             "what events do i have", "do i have any events", "check my calendar", "check my schedule",
             "show my calendar", "show me my calendar", "show my schedule", "show me my schedule",
             "show my events", "show me my events", "list my events":
            kind = .events
        case "when am i free", "when do i have free time", "do i have free time", "do i have any free time",
             "find free time", "find me free time", "find some free time", "find me some free time",
             "show my free time", "show me my free time":
            kind = .freeTime
        case "can i fit in a run before dinner", "when am i free before dinner":
            kind = .beforeDinner
        default:
            return nil
        }

        // One local civil day, end exclusive. The next day starts at this
        // day's end, even across a clock change or a missing local midnight.
        let tomorrow = query.2 == "tomorrow"
        guard let today = calendar.dateInterval(of: .day, for: now),
              let day = tomorrow ? calendar.dateInterval(of: .day, for: today.end) : today else { return nil }
        if kind == .events { return .events(start: day.start, end: day.end) }

        // Look for one hour from now (8 AM for tomorrow). Dinner means
        // 6 PM local time. Never roll an expired window into another day.
        func localHour(_ hour: Int) -> Date? {
            guard let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day.start, matchingPolicy: .strict),
                  date >= day.start, date < day.end else { return nil }
            return date
        }
        guard let start = tomorrow ? localHour(8) : now,
              let end = kind == .beforeDinner ? localHour(18) : day.end, start < end else { return nil }
        return .availability(start: start, end: end, minutes: 60)
    }

    // Restrict bare destinations. "Add salt to pasta" and "Add Alex to
    // Contacts" have the same syntax as an add to a named reminder list.
    private static func reminderRequest(title: Substring, target: Substring) -> DeviceAction? {
        guard title.wholeMatch(of: /\p{L}+(?: \p{L}+){0,5}/) != nil,
              validWords(title), untimed(title) else { return nil }
        if target.lowercased() == "my reminders" {
            return .addReminder(title: String(title), list: nil)
        }
        if let groceries = target.wholeMatch(of: /(?i)(?:my |the )?(groceries)/) {
            return .addReminder(title: String(title), list: String(groceries.1))
        }
        guard let list = target.wholeMatch(of: /(?i)(?:my |the )?(.+) list/),
              validList(list.1), untimed(list.1) else { return nil }
        return .addReminder(title: String(title), list: String(list.1))
    }

    private static func validName(_ value: Substring) -> Bool {
        value.wholeMatch(of: /\p{L}+(?:[ '’\-]\p{L}+){0,5}/) != nil &&
            !value.contains(/(?i)['’]s\b/) && validWords(value)
    }

    private static func validList(_ value: Substring) -> Bool {
        validName(value) && !value.lowercased().split(separator: " ").contains {
            ["a", "an", "default", "usual", "same", "right", "list", "lists", "reminder", "reminders",
             "calendar", "contacts"].contains($0)
        }
    }

    // Reject clause boundaries, indirect references and bulk requests even
    // when they would fit inside a short name or title.
    private static func validWords(_ value: Substring) -> Bool {
        !value.lowercased().split(whereSeparator: { !$0.isLetter }).contains {
            switch $0 {
            case "and", "or", "nor", "plus", "also", "then", "but", "if", "unless", "when", "whether",
                 "only", "maybe", "perhaps", "instead", "except", "not", "no", "never", "without",
                 "to", "from", "for", "with", "in", "on", "of", "into", "my", "the", "your", "our",
                 "this", "that", "these", "those", "it", "them", "me", "all", "every", "both", "each",
                 "any", "everything", "everyone", "anything", "something", "some", "another", "other",
                 "either", "neither", "whichever", "whatever", "several", "multiple", "items", "reminders",
                 "his", "her", "their", "its", "you", "he", "she", "they", "we", "hers", "mine",
                 "please", "add", "show", "delete", "remove", "send", "ask", "suggest", "should", "would",
                 "could", "can", "will", "do", "don", "bot", "assistant":
                true
            default: false
            }
        }
    }

    // The store can create only one plain reminder. Numbers, punctuation
    // and quoted text are excluded by the title and list grammars above.
    private static func untimed(_ value: Substring) -> Bool {
        !value.lowercased().split(whereSeparator: { !$0.isLetter }).contains {
            switch $0 {
            case "today", "tomorrow", "tonight", "yesterday", "now", "later", "soon", "next", "due", "by",
                 "at", "before", "after", "until", "during", "around", "morning", "afternoon", "evening",
                 "night", "noon", "midnight", "am", "pm", "daily", "weekly", "monthly", "yearly", "repeat",
                 "day", "week", "weekend", "month", "year", "minute", "minutes", "hour", "hours",
                 "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
                 "mon", "tue", "wed", "thu", "fri", "sat", "sun",
                 "january", "february", "march", "april", "may", "june", "july", "august", "september",
                 "october", "november", "december":
                true
            default: false
            }
        }
    }
}
