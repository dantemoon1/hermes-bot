/// Local to one conversation. A revision may move a pending action once.
/// Scrolling, repeating the same snapshot or settling it must never move it again.
public struct ActionPlacement: Equatable, Sendable {
    public let anchor: String
    public let revision: String

    public init(revision: String, origin: String, previous: Self?, visible: Bool, stillPresent: Bool) {
        self.revision = revision
        if let previous, stillPresent, previous.revision == revision || visible {
            anchor = previous.anchor
        } else {
            anchor = origin
        }
    }
}
