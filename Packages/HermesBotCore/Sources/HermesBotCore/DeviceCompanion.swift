import Foundation

/// Platform-owned chat results stay in memory and never become gateway rows.
@MainActor public protocol DeviceCard {}

@MainActor public protocol DeviceCompanion: AnyObject {
    func handles(_ words: String) -> Bool
    func begin(_ words: String, guide: Bool, coffeeAdvice: @escaping CoffeeAdvice) -> (any DeviceCard)?
    func cancelAll()
    func refresh()
}

public enum DeviceGuide {
    public static func requested(_ words: String) -> Bool {
        let question = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return question.wholeMatch(of: /(?:please )?(?:what can (?:you|hermie|my bots) do(?: (?:on|with|from) (?:my |this )?(?:iphone|ipad|phone|device)(?: data)?)?|(?:how do i (?:connect|manage)|show me|what can (?:you|hermie) access on) (?:my |this )?(?:iphone|ipad|phone|device)(?: connections| permissions)?|(?:your |hermie )?capabilities|help)[.?!]?/) != nil
    }
}
