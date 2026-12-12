import HermesKit

extension ReasoningLevel {
    /// The level in words.
    public var title: String {
        switch self {
        case .off: "Off"
        case .minimal: "Minimal"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "Extra high"
        case .max: "Max"
        case .ultra: "Ultra"
        }
    }

    /// The levels to offer for a model, with the bot's own among them when it is one
    /// outside the usual ones (Off only where the model's thinking can be turned off).
    public static func choices(for capabilities: ModelCapabilities, keeping current: ReasoningLevel?) -> [ReasoningLevel] {
        var levels = offered.filter { $0 != .off || capabilities.canTurnOffReasoning }
        if let current, current != .off, !levels.contains(current) {
            levels.append(current)
            levels.sort { allCases.firstIndex(of: $0)! < allCases.firstIndex(of: $1)! }
        }
        return levels
    }
}
