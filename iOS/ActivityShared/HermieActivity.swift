import ActivityKit
import Foundation
import HermesBotUI

/// Visible to the system. All conversation identifiers stay in the app.
struct HermieActivity: ActivityAttributes {
    enum Phase: String, Codable, Hashable { case working, waiting, finished, failed, stopped }

    /// Also produced by Push/relay. Keep optional additions compatible with old relays.
    struct ContentState: Codable, Hashable {
        let phase: Phase
    }

    let route: UUID
    let started: Date
    let team: Bool
    /// The bot's anonymous face (a shape and a colour), so concurrent bots can be told apart.
    /// Nil for groups and anything without one bot. Stays on the device: only `ContentState`
    /// travels over APNs.
    let look: AvatarLook?

    init(route: UUID, started: Date, team: Bool, look: AvatarLook? = nil) {
        self.route = route
        self.started = started
        self.team = team
        self.look = team ? nil : look
    }

    var url: URL { URL(string: "hermie-work://open/\(route.uuidString)")! }
}

extension HermieActivity {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        route = try values.decode(UUID.self, forKey: .route)
        started = try values.decode(Date.self, forKey: .started)
        team = try values.decode(Bool.self, forKey: .team)
        // Activities started by older builds have none, and a newer build's unfamiliar
        // style never costs the activity itself.
        look = try? values.decodeIfPresent(AvatarLook.self, forKey: .look)
    }
}
