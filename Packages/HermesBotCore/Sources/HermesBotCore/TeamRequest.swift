import Foundation
import HermesBotUI
import HermesKit

/// A one-message invitation, scoped to a snapshot of local teammates. Store
/// only canonical handles in the prompt. In particular a display name or
/// profile description is never interpolated as an instruction.
public struct TeamRequest: Equatable, Sendable {
    public let ids: [Bot.ID]
    public let automatic: Bool

    // Hermes calls the default profile @hermes unless that name is taken.
    // Remember both identity and addressing across a rename or roster change.
    let mainAlias: Bool

    init?(ids: [Bot.ID], automatic: Bool, mainAlias: Bool) {
        guard !ids.isEmpty, Set(ids).count == ids.count,
              ids.allSatisfy({ $0.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) != nil }),
              !mainAlias || (ids.contains("default") && !ids.contains("hermes")) else { return nil }
        self.ids = ids
        self.automatic = automatic
        self.mainAlias = mainAlias
    }

    @MainActor public init?(bots: [Bot], automatic: Bool, lead: Bot, roster: RosterModel) {
        self.init(ids: bots.map(\.id), automatic: automatic,
                  mainAlias: bots.contains { $0.isDefault && roster.handle(of: $0) == "hermes" })
        guard available(for: lead, in: roster) else { return nil }
    }

    @MainActor public func available(for lead: Bot, in roster: RosterModel) -> Bool {
        guard !roster.deleting.contains(lead.id), roster.bots.contains(where: { $0.id == lead.id }) else { return false }
        let candidates = roster.teammates(for: lead)
        return ids.allSatisfy { id in
            candidates.contains { $0.id == id && roster.handle(of: $0) == handle(id) }
        }
    }

    private func handle(_ id: String) -> String { mainAlias && id == "default" ? "hermes" : id }

    @MainActor public func label(for lead: Bot, in roster: RosterModel) -> String {
        if automatic { return "Let \(lead.title) choose" }
        let names = ids.map { id in roster.bots.first { $0.id == id }?.title ?? "@\(handle(id))" }
        return names.count > 2 ? "With \(names[0]) and \(names.count - 1) others" : "With " + names.joined(separator: " and ")
    }

    // Frozen format. The explicit Space variant prevents user-authored text
    // that happens to start with another request from being folded twice.
    static let prefix = "[Hermie Team] "
    private static let choose = "Choose relevant helpers from "
    private static let selected = "Ask each of "
    private static let work = """
    . For this request only, use message_agent with expects_reply=true for these local handles. Ask one bot per call. \
    Give each a focused question and only necessary context. Never forward private history, files or credentials. \
    Ask for advice only, no further delegation or external actions. You own the result. A queued message is not an answer. \
    Follow the tool’s reply instructions. If replies arrive later, give a short progress update and combine actual answers when they arrive. \
    Give me one clear answer in your voice. Mention any missing input or unavailable tools honestly. Keep technical steps private unless requested.
    """
    private static let ownership = """
     You alone maintain this Space and its schedule. Keep its path private. Answer questions without editing. \
    For a new Space, show a useful first version with pending items marked if needed. For creations and requested edits, \
    update that same file when later replies arrive. Do not delegate on scheduled runs.
    """

    func message(_ words: String, space: SpaceRequest?) -> String {
        let names = ids.map { id in "@" + handle(id) + (mainAlias && id == "default" ? " (default)" : "") }
        let lead = Self.prefix + (automatic ? Self.choose : Self.selected)
        let note = lead + names.joined(separator: ", ") + Self.work + (space == nil ? "" : Self.ownership)
        return note + "\n\n" + (space?.message(words) ?? words)
    }

    static func split(_ text: String) -> (ChatRequest, String)? {
        guard text.hasPrefix(prefix), let boundary = text.range(of: "\n\n") else { return nil }
        let note = text[..<boundary.lowerBound].dropFirst(prefix.count)
        let auto = note.hasPrefix(choose)
        guard auto || note.hasPrefix(selected) else { return nil }
        let space = note.hasSuffix(ownership)
        let header = note.dropLast(space ? ownership.count : 0)
        guard header.hasSuffix(work) else { return nil }
        let list = header.dropFirst(auto ? choose.count : selected.count).dropLast(work.count)
        let names = list.components(separatedBy: ", ")
        let alias = "@hermes (default)"
        guard names.allSatisfy({ $0.hasPrefix("@") }),
              let team = Self(ids: names.map { $0 == alias ? "default" : String($0.dropFirst()) },
                              automatic: auto, mainAlias: names.contains(alias)) else { return nil }
        let body = String(text[boundary.upperBound...])
        if !space { return (.team(team, nil), body) }
        guard let nested = SpaceRequest.split(body) else { return nil }
        return (.team(team, nested.request), nested.body)
    }
}

extension RosterModel {
    public func teammates(for lead: Bot) -> [Bot] {
        bots.filter { $0.id != lead.id && !deleting.contains($0.id)
            && $0.id.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) != nil }
    }

    public func activity(for handoffs: [Handoff]) -> [TeamActivity.Entry] {
        handoffs.map { handoff in
            let bot = handoff.recipient(among: bots)
            let name = bot.map { ShownText.visible($0.title, oneLine: true) } ?? "@\(handoff.handle)"
            let detail = switch handoff.status {
            case .attempted: "Tried to reach \(name)"
            case .queued: "Queued for \(name)"
            case .answered: "\(name) answered"
            case .finished: "No reply from \(name)"
            case .failed: "Couldn’t reach \(name)"
            case .cancelled: "Request to \(name) cancelled"
            case .unknown: "No confirmation from \(name)"
            }
            return TeamActivity.Entry(name: name, detail: detail, answered: handoff.status == .answered,
                                      queued: handoff.status == .queued, id: bot?.id, face: bot.map { look(for: $0) })
        }
    }
}
