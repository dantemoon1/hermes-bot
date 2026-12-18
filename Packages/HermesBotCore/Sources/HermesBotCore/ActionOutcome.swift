import Foundation
import HermesBotUI
import HermesKit

/// A report from the agent, not a signed merchant receipt. Only the last
/// assistant reply of a matching stored turn can settle a card. A tool call
/// alone, an interim answer, quoted page text or an accepted prompt cannot.
struct ActionOutcome {
    let request: String
    let status: ActionStatus
    /// The stored reply that reported it, when there is one.
    var row: Int? = nil

    static func reports(_ messages: [ChatMessage]) -> [Self] {
        var results = [Self]()
        var turn: (text: String, id: String)?
        var called = false
        var returned = false
        var reply: String?
        var replyRow: Int?
        var markers = 0

        func finish() {
            guard let turn else { return }
            var status = ActionStatus.unknown
            if markers == 1, let reply, let result = parse(reply, id: turn.id) {
                switch result {
                case "page", "service": if returned { status = .confirmed }
                case "changed": status = .changed
                case "failed": status = .failed
                case "input": status = .needsInput
                default: break
                }
            }
            results.append(Self(request: turn.text, status: status, row: reply == nil ? nil : replyRow))
        }

        for row in messages {
            if row.role == "user" || row.role == "system" {
                finish()
                turn = nil
                called = false
                returned = false
                reply = nil
                replyRow = nil
                markers = 0
                if row.role == "user", row.id >= 0, row.isHidden || row.isPersons, row.displayKind != "steer",
                   let id = identifier(row.text) {
                    turn = (row.text, id)
                }
            } else if turn != nil, row.id >= 0, !row.isHidden {
                if row.role == "assistant" {
                    if row.text.contains("::outcome{") { markers += 1 }
                    if !row.toolCalls.isEmpty {
                        called = true
                        returned = false
                        reply = nil
                    } else {
                        reply = row.text
                        replyRow = row.id
                    }
                } else if row.role == "tool", called {
                    returned = true
                    reply = nil
                }
            }
        }
        finish()
        return results
    }

    static func identifier(_ text: String) -> String? {
        guard text.hasPrefix("Hermie "), let first = text.split(separator: "\n", maxSplits: 1).first,
              let match = first.wholeMatch(of: /Hermie (?:action|status) ([0-9a-f]{12})/) else { return nil }
        return String(match.1)
    }

    static func parse(_ text: String, id: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        // Track fences so a tag quoted in a code block, such as an order number,
        // can never report a result. Fence lines themselves count as fenced.
        var fenced = [Bool]()
        var fence: Character?
        for line in lines {
            let content = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = fence {
                fenced.append(true)
                if content.hasPrefix(String(repeating: open, count: 3)) { fence = nil }
            } else if content.hasPrefix("```") {
                fence = "`"
                fenced.append(true)
            } else if content.hasPrefix("~~~") {
                fence = "~"
                fenced.append(true)
            } else {
                fenced.append(false)
            }
        }
        guard let index = lines.lastIndex(where: {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }), !fenced[index] else { return nil }
        // The tag must be the final non-empty line, appear once outside a fence,
        // and never inside one. A sample marker alongside a real one still fails.
        guard lines.indices.filter({ !fenced[$0] && lines[$0].contains("::outcome{") }) == [index],
              !lines.indices.contains(where: { fenced[$0] && lines[$0].contains("::outcome{") }) else {
            return nil
        }
        let candidate = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tag = candidate.wholeMatch(of:
                /::outcome\{id=([0-9a-f]{12}) result=(page|service|failed|changed|input|unknown)\}/),
              tag.1 == id else { return nil }
        return String(tag.2)
    }
}
