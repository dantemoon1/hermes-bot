import Foundation

/// Fourteen complete local days and a separate, potentially partial today.
/// Sleep uses noon-to-noon, labeled by the day the night ended.
struct WellnessWindow {
    let calendar: Calendar
    let start: Date
    let now: Date
    let dates: [Date]

    init(now: Date = .now, calendar: Calendar = .current) {
        self.now = now
        self.calendar = calendar
        let today = calendar.startOfDay(for: now)
        let list = (-14...0).map { calendar.date(byAdding: .day, value: $0, to: today)! }
        dates = list
        start = list[0]
    }

    init(start: Date, end: Date, calendar: Calendar = .current) {
        self.calendar = calendar
        self.start = start
        self.now = max(start, end)
        let firstDay = calendar.startOfDay(for: start)
        let lastDay = calendar.startOfDay(for: self.now)
        var list: [Date] = []
        var cursor = firstDay
        while cursor <= lastDay && list.count < 367 {
            list.append(cursor)
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        dates = list.isEmpty ? [firstDay] : list
    }

    func night(_ index: Int) -> DateInterval {
        let end = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: dates[index])!
        return DateInterval(start: calendar.date(byAdding: .day, value: -1, to: end)!, end: min(end, now))
    }

    // Sleep stages from two watches or two apps can overlap. Count the
    // union, never "in bed" or "awake", and never fill gaps with zeros.
    static func sleepMinutes(_ intervals: [DateInterval], during night: DateInterval) -> Double? {
        var through = night.start
        var seconds = 0.0
        for period in intervals.sorted(by: { $0.start < $1.start }) {
            let end = min(period.end, night.end)
            seconds += max(0, end.timeIntervalSince(max(through, period.start)))
            through = max(through, end)
        }
        return seconds > 0 ? seconds / 60 : nil
    }
}

struct WellnessSeries: Identifiable {
    let metric: WellnessMetric
    let window: WellnessWindow
    let values: [Double?]

    var id: WellnessMetric { metric }
    var previous: [Double] { values.prefix(7).compactMap { $0 } }
    var recent: [Double] { values.count >= 14 ? values[7..<14].compactMap { $0 } : [] }
    var hasData: Bool { values.contains { $0 != nil } }
    var summary: Double? { aggregate(recent) }
    var baseline: Double? { aggregate(previous) }
    var label: String { metric.totalsWeek ? "total" : "daily average" }

    private func aggregate(_ data: [Double]) -> Double? {
        guard !data.isEmpty else { return nil }
        return data.reduce(0, +) / Double(metric.totalsWeek ? 1 : data.count)
    }

    var comparison: String {
        guard let summary else { return "No records for the last seven full days." }
        guard let baseline else { return "No records for the week before." }
        let change = metric.format(abs(summary - baseline))
        if metric.format(summary) == metric.format(baseline) { return "Same as the week before." }
        return "\(change) \(summary > baseline ? "more" : "less") than the week before."
    }

    var coverage: String {
        "\(recent.count) of 7 days recorded · \(previous.count) of 7 before"
    }

    var peak: Int? {
        guard values.count >= 14 else { return nil }
        return (7..<14).filter { values[$0] != nil }.max { (values[$0] ?? 0) < (values[$1] ?? 0) }
    }

    func sentence(_ period: WellnessIntent.Period) -> String? {
        if period == .today || period == .yesterday {
            let day = period == .today ? 14 : 13
            guard day < values.count else { return nil }
            let when = period == .today ? (metric == .sleep ? "last night" : "today") : "yesterday"
            return values[day].map { "\(metric.name) \(when) · \(metric.format($0))" }
        }
        guard let summary else { return nil }
        func coverage(_ days: Int) -> String {
            days == 7 ? "" : " (\(days) \(days == 1 ? "day" : "days"))"
        }
        let verb = metric.totalsWeek ? "totaled" : "averaged"
        var line = "\(metric.name) \(verb) \(metric.format(summary))" + coverage(recent.count)
        if let baseline {
            if metric.format(summary) == metric.format(baseline) {
                line += ", the same as the previous week"
            } else {
                let change = metric.format(abs(summary - baseline))
                line += ", \(summary > baseline ? "up" : "down") \(change) from \(metric.format(baseline))"
            }
            line += coverage(previous.count)
        }
        return line + "."
    }

    var observation: String? {
        guard recent.count >= 2, let peak, let high = values[peak], let low = recent.min(),
              metric.format(high) != metric.format(low) else { return nil }
        let day = window.dates[peak].formatted(.dateTime.weekday(.wide))
        switch metric {
        case .sleep: return "Your longest sleep was \(metric.format(high)) on \(day)."
        case .workouts, .runs, .exercise: return "\(day) was your most active day for \(metric.name.lowercased()) at \(metric.format(high))."
        case .steps: return "You took the most steps on \(day) with \(metric.format(high))."
        case .heart, .restingHeart, .variability: return nil
        default: return "\(metric.name) peaked at \(metric.format(high)) on \(day)."
        }
    }

    var nextStep: String {
        if recent.count < 2 { return "Check back after a few more days of \(metric.name.lowercased()) records to see a pattern." }
        let day = peak.map { window.dates[$0].formatted(.dateTime.weekday(.wide)) } ?? ""
        switch metric {
        case .sleep:
            return "This week, think back to the evening before \(day). Try repeating that wind-down on two nights, then compare your sleep here."
        case .workouts, .runs, .exercise:
            return "If \(day)’s schedule worked well, set aside the same time next week."
        case .steps, .activeEnergy, .distance:
            return "What made it easy to move on \(day)? Keep one part of that routine this week and see how your days compare."
        case .restingHeart, .heart, .variability:
            return "Check the same measure again after seven days. Compare days with similar routines before drawing conclusions."
        default:
            return "For the next week, log \(metric.name.lowercased()) at the same time each day. That makes gaps easier to spot when you compare weeks."
        }
    }
}

struct WellnessRun {
    let seconds: Double
    let kilometers: Double?

    var pace: Int? {
        guard let kilometers, kilometers.isFinite, kilometers > 0, (60...3600).contains(seconds / kilometers) else { return nil }
        return Int((seconds / kilometers).rounded())
    }

    var summary: String {
        let duration = WellnessMetric.runs.format(seconds / 60)
        guard let kilometers, let pace else { return duration }
        return "\(duration) · \(WellnessMetric.distance.format(kilometers)) · \(pace / 60):\(String(format: "%02d", pace % 60))/km"
    }
}

struct WellnessReport {
    let series: [WellnessSeries]
    var runs: [WellnessRun] = []

    var runComparison: String? {
        guard let latest = runs.first else { return nil }
        var lines = ["Latest run · " + latest.summary]
        if runs.count > 1 {
            lines.append("Previous run · " + runs[1].summary)
            if let pace = latest.pace, let prior = runs[1].pace {
                lines.append(pace == prior ? "Your pace was the same." : "Your pace was \(abs(prior - pace)) sec/km \(pace < prior ? "faster" : "slower").")
            }
        }
        return lines.joined(separator: "\n")
    }
    var available: [WellnessSeries] { series.filter(\.hasData) }

    // Compare like with like. A day without a workout record isn't proof
    // of rest, and a coincident pattern isn't evidence of causation.
    var overlap: String? { overlap(for: nil) }

    func overlap(for metric: WellnessMetric?) -> String? {
        guard let sleep = series.first(where: { $0.metric == .sleep }),
              let activity = series.first(where: { $0.metric.totalsWeek && (metric == nil || metric == .sleep || metric == $0.metric) }),
              sleep.values.count >= 14, activity.values.count >= 14 else { return nil }
        let pairs = (7..<14).compactMap { index -> (Int, Double, Double)? in
            guard let minutes = activity.values[index], let duration = sleep.values[index] else { return nil }
            return (index, minutes, duration)
        }
        guard pairs.count >= 2, let longest = pairs.max(by: { $0.1 < $1.1 }),
              let shortest = pairs.min(by: { $0.1 < $1.1 }), longest.1 > shortest.1 else { return nil }
        let unit = activity.metric == .runs ? "running" : "workout"
        return "You slept \(sleep.metric.format(longest.2)) on your \(activity.metric.format(longest.1)) \(unit) day and \(sleep.metric.format(shortest.2)) on your \(activity.metric.format(shortest.1)) day."
    }

    func answer(_ period: WellnessIntent.Period, interpretation: String? = nil, detail: Bool = false) -> String {
        let rows = available.filter { $0.sentence(period) != nil }
        guard let first = rows.first else {
            if let runComparison, period == .weeks || period == .plan { return runComparison }
            return "No records to show for that time. You can check Hermie’s access in Health."
        }
        if detail { return interpretation ?? [first.observation, first.nextStep].compactMap { $0 }.joined(separator: " ") }
        var lines = rows.compactMap { $0.sentence(period) }
        if let runComparison, period == .weeks || period == .plan {
            lines[0] = "Last 7 full days\n" + lines[0]
            lines.insert(runComparison, at: 0)
        }
        if period == .weeks || period == .plan {
            if let overlap { lines.append(overlap) }
            if let interpretation { return (lines + [interpretation]).joined(separator: "\n\n") }
            if period == .plan, let observation = first.observation {
                lines.append(observation)
            }
            if period == .plan { lines.append(first.nextStep) }
        }
        return lines.joined(separator: "\n\n")
    }

    static func sample(_ metrics: Set<WellnessMetric>, entries: [WellnessEntry], window: WellnessWindow) -> Self {
        let rows = WellnessMetric.allCases.filter(metrics.contains).map { metric in
            var values: [Double?] = switch metric {
            case .sleep: [380, 410, 402, 394, 408, 431, 417, 409, 442, 421, 470, 450, 429, 459, 447]
            case .workouts: [25, nil, 42, nil, 28, nil, nil, 30, nil, 35, 50, nil, 20, nil, 22]
            case .runs: [25, nil, nil, nil, 28, nil, nil, 30, nil, 35, nil, nil, nil, nil, 22]
            case .steps: [5220, 7010, 8432, 4123, 6789, 5632, 5980, 7242, 6800, 8713, 9900, 7070, 8575, 6170, 3450]
            case .distance: [4, 5, 6, 3, 5, 4, 4, 5, 5, 6, 7, 5, 6, 4, 2.4]
            case .exercise: [28, 10, 45, 20, 33, 15, 20, 33, 20, 40, 54, 24, 27, 17, 23]
            case .activeEnergy: [224, 159, 370, 261, 320, 280, 210, 384, 302, 400, 501, 266, 360, 243, 201]
            case .heart: [75, 71, 81, 77, 73, 75, 70, 74, 70, 74, 79, 71, 77, 71, 72]
            case .restingHeart: [63, 60, 62, 64, 61, 63, 61, 60, 61, 60, 62, 60, 59, 58, 60]
            case .variability: [40, 41, 42, 45, 39, 45, 47, 45, 47, 43, 46, 42, 45, 47, 45]
            case .water: [1200, 1400, 1250, 1500, 1600, 1100, 1350, 1500, 1700, 1550, 1750, 1800, 1300, 1400, 750]
            case .calories: [2030, 2075, 2120, 1980, 1870, 2200, 2020, 2050, 2030, 2100, 2230, 1970, 2000, 1920, 740]
            case .protein: [90, 75, 93, 86, 80, 91, 75, 90, 89, 99, 101, 88, 91, 82, 38]
            case .carbs: [260, 273, 245, 260, 245, 281, 240, 245, 246, 264, 265, 260, 260, 250, 93]
            case .fat: [70, 76, 85, 66, 63, 79, 84, 79, 76, 72, 85, 64, 66, 66, 24]
            case .fiber: [20, 22, 24, 19, 18, 22, 22, 25, 25, 22, 28, 23, 25, 24, 11]
            }
            for entry in entries {
                if let amount = entry.amounts[metric] { values[14] = (values[14] ?? 0) + amount }
            }
            return WellnessSeries(metric: metric, window: window, values: values)
        }
        let runs = metrics.contains(.runs) ? [WellnessRun(seconds: 1320, kilometers: 4), WellnessRun(seconds: 2100, kilometers: 6)] : []
        return WellnessReport(series: rows, runs: runs)
    }
}
