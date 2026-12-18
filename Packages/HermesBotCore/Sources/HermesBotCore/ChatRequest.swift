import Foundation
import HermesKit
import SwiftUI

/// A reference attached to an editable message. Only the exact, known
/// envelope is folded. What to do with the routine stays in the visible text.
public enum ChatRequest: Equatable, Sendable {
    case space(SpaceRequest)
    case team(TeamRequest, SpaceRequest?)
    case newRoutine
    case routine(String)

    // Frozen wire text. Add a separate variant when changing these prompts
    // so stored transcripts still fold. Routine names stay local.
    private static let create = "[Hermie Routine] Ask for any missing details before scheduling on this profile. Verify the saved schedule before confirming when it will run.\n\n"
    private static let lead = "[Hermie Routine] Use routine ID "
    private static let tail = " on this profile only. Report the result or next step in plain language. Verify any schedule before confirming it.\n\n"

    public func message(_ body: String) -> String {
        switch self {
        case .team(let team, let space): team.message(body, space: space)
        case .space(let request): request.message(body)
        case .newRoutine: Self.create + body
        case .routine(let id): Self.lead + id + Self.tail + body
        }
    }

    public static func split(_ text: String) -> (request: Self, body: String)? {
        if text.hasPrefix(TeamRequest.prefix) { return TeamRequest.split(text) }
        if let space = SpaceRequest.split(text) { return (.space(space.request), space.body) }
        if text.hasPrefix(create) { return (.newRoutine, String(text.dropFirst(create.count))) }
        guard text.hasPrefix(lead), let end = text.range(of: tail) else { return nil }
        let id = String(text[..<end.lowerBound].dropFirst(lead.count))
        guard id != "unknown", id.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}/) != nil else { return nil }
        return (.routine(id), String(text[end.upperBound...]))
    }

    static func preview(_ text: String) -> String {
        if text.hasPrefix(TeamRequest.prefix) { return split(text)?.body ?? "Team request" }
        if text.hasPrefix(lead) || text.hasPrefix("[Hermie Routine] Ask for any missing details") {
            return split(text)?.body ?? "Routine"
        }
        return SpaceRequest.preview(text)
    }

    public var isRoutine: Bool {
        switch self {
        case .routine, .newRoutine: true
        case .team, .space: false
        }
    }

    public var team: TeamRequest? {
        if case .team(let team, _) = self { return team }
        return nil
    }

    public var symbol: String { team != nil ? "person.2" : isRoutine ? "clock" : "square.stack" }
    public var clearLabel: String {
        team != nil ? "Remove teammates" : isRoutine ? "Clear routine context" : "Clear Space context"
    }

    public func removingTeam(from body: String) -> String {
        if case .team(_, let space) = self { return space?.message(body) ?? body }
        return body
    }

    @MainActor public func title(for bot: Bot, in roster: RosterModel) -> String {
        switch self {
        case .team(let team, let space):
            let name = team.label(for: bot, in: roster)
            guard let space else { return name }
            return ChatRequest.space(space).title(for: bot, in: roster) + " · " + name
        case .newRoutine: return "New routine"
        case .routine(let id): return roster.routineTitles[bot.id]?[id] ?? "Routine"
        case .space(let space):
            switch space {
            case .build: return space.label
            case .ask(let file), .schedule(let file), .redesign(let file):
                return bot.spacePanels.first { $0.path == file }?.title ?? space.label
            }
        }
    }
}

extension ChatModel {
    /// Undo restores the full request. Both editors show only the person's
    /// words, retaining the target until they explicitly detach it.
    public func draftReference(for target: ChatTarget) -> (request: ChatRequest, body: String)? {
        guard target.bot != nil, questions.clarifying == nil, shareReview == nil else { return nil }
        return ChatRequest.split(draft)
    }

    public func draftText(for target: ChatTarget) -> Binding<String> {
        Binding(get: { self.draftReference(for: target)?.body ?? self.draft }, set: { value in
            self.draft = self.draftReference(for: target)?.request.message(value) ?? value
        })
    }
}
