import Foundation
import HermesBotUI
import WidgetKit

/// Only three counts and an optional anonymous face style. They expire together.
/// No conversation IDs, gateway details, names or message previews.
struct CatchUpCounts: Codable, Equatable, Sendable {
    static let kind = "Hermie.CatchUp"
    static let lifetime: TimeInterval = 30 * 60

    let decisions: Int
    let updates: Int
    let working: Int
    var lead: AvatarLook?

    var lines: [String] {
        var lines: [String] = []
        if decisions > 0 { lines.append(decisions == 1 ? "1 needs you" : "\(decisions) need you") }
        if updates > 0 { lines.append(updates == 1 ? "1 update" : "\(updates) updates") }
        if working > 0 { lines.append("\(working) in progress") }
        return lines.isEmpty ? ["All caught up"] : lines
    }

    private static var file: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.dantemoon1.hermes-bot.ios.controls")?
            .appending(path: "CatchUp.json")
    }

    struct Snapshot: Codable {
        let counts: CatchUpCounts
        let expires: Date

        init(_ counts: CatchUpCounts, now: Date) {
            self.counts = counts
            expires = now.addingTimeInterval(lifetime)
        }

        static func current(_ data: Data, now: Date) -> Self? {
            guard let snapshot = try? JSONDecoder().decode(Self.self, from: data),
                  snapshot.expires > now, snapshot.expires.timeIntervalSince(now) <= lifetime else { return nil }
            return snapshot
        }
    }

    static func read(now: Date) -> Snapshot? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        return Snapshot.current(data, now: now)
    }

    #if !HERMIE_WIDGET
    static func publish(_ counts: Self?) {
        guard var file else { return }
        if let counts {
            do {
                // Readable while locked after the first unlock: three anonymous counts and a face style only.
                try JSONEncoder().encode(Snapshot(counts, now: .now))
                    .write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? file.setResourceValues(values)
            } catch {
                try? FileManager.default.removeItem(at: file)
            }
        } else {
            try? FileManager.default.removeItem(at: file)
        }
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }
    #endif
}

extension CatchUpCounts {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        decisions = try values.decode(Int.self, forKey: .decisions)
        updates = try values.decode(Int.self, forKey: .updates)
        working = try values.decode(Int.self, forKey: .working)
        // Preserve counts from older builds and ones with unfamiliar styles.
        lead = try? values.decode(AvatarLook.self, forKey: .lead)
    }
}
