import Foundation
import HermesKit

/// The models offered in the picker, in the order shown, for what has been typed.
public enum ModelList {
    public struct Row: Identifiable, Equatable, Sendable {
        /// Unique across the list: a featured model is listed again under its provider.
        public let id: String
        public let choice: ModelChoice
        /// Said on the right: the provider, where the section does not already say it.
        public let detail: String
    }

    public struct Section: Identifiable, Equatable, Sendable {
        public let id: String
        public let title: String
        /// How many of the provider's models are listed. Nil for Featured.
        public let count: Int?
        public let rows: [Row]
    }

    /// With nothing typed: the gateway's featured models first, then every provider's.
    /// With words typed: the models whose name, or provider's name, holds every word, by
    /// provider. Capitals and accents make no difference.
    public static func sections(_ options: ModelOptions, query: String) -> [Section] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var sections: [Section] = []
        if words.isEmpty {
            let featured = options.providers.flatMap { provider in
                provider.featured.map { Row(id: "featured \(provider.slug) \($0)", choice: ModelChoice(provider: provider.slug, model: $0), detail: provider.name) }
            }
            if !featured.isEmpty { sections.append(Section(id: "featured", title: "Featured", count: nil, rows: featured)) }
        }
        for provider in options.providers {
            let models = provider.models.filter { model in
                words.allSatisfy { "\(provider.name) \(model)".range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            }
            guard !models.isEmpty else { continue }
            sections.append(Section(
                id: provider.slug, title: provider.name, count: models.count,
                rows: models.map { Row(id: "\(provider.slug) \($0)", choice: ModelChoice(provider: provider.slug, model: $0), detail: "") }))
        }
        return sections
    }

    /// The row to light: the one `id` names while it is still listed, else the bot's own
    /// model, else the first.
    public static func lit(_ id: String?, current: ModelChoice?, in rows: [Row]) -> Row? {
        rows.first { $0.id == id } ?? rows.first { $0.choice == current } ?? rows.first
    }

    /// The row `step` away, stopping at the ends.
    public static func step(_ step: Int, from id: String?, in rows: [Row]) -> Row? {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return rows.first }
        return rows[min(max(index + step, 0), rows.count - 1)]
    }
}
