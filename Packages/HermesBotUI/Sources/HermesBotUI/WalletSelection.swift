import Foundation
import HermesKit

enum WalletSelection {
    /// Display hint only. Never select an ID to send based on assistant text.
    static func current(in items: [WalletItem], review: [String]) -> String? {
        guard review.count == 6 else { return nil }
        let matches = items.filter { item in
            if item.kind == .card { return item.summary.caseInsensitiveCompare(review[3]) == .orderedSame }
            let label = review[2].components(separatedBy: " · ").first ?? ""
            return item.label.caseInsensitiveCompare(label) == .orderedSame
        }
        return matches.count == 1 ? matches[0].id : nil
    }

    static func validNumber(_ input: String) -> Bool {
        let digits = input.filter { $0 != " " && $0 != "-" }
        guard (12...19).contains(digits.count), Set(digits).count > 1 else { return false }
        var total = 0
        for (index, char) in digits.reversed().enumerated() {
            guard char.isASCII, let n = char.wholeNumberValue else { return false }
            let value = index.isMultiple(of: 2) ? n : n * 2
            total += value > 9 ? value - 9 : value
        }
        return total.isMultiple(of: 10)
    }

    static func validExpiry(_ input: String, now: Date = .now) -> Bool {
        guard let match = input.wholeMatch(of: /(0[1-9]|1[0-2])\/([0-9]{2})/),
              let month = Int(match.1), let year = Int(match.2) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let current = calendar.dateComponents([.year, .month], from: now)
        return (2000 + year, month) >= (current.year ?? 0, current.month ?? 0)
    }
}
