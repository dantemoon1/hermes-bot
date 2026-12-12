import SwiftUI

/// Keeps a chat where it was scrolled as its width changes: folded or unfolded, turned, in
/// a window being resized, or beside a pane that opens. Its rows are then all of other
/// heights, and the same distance from the top or the end is somewhere else in what was
/// said. What was under the bar over the chat is put back there.
///
/// Not state: it changes with every step of a scroll, and nothing is drawn from it.
@MainActor
final class ScrollPlace {
    /// The space the rows are measured in: all that scrolls, from its top.
    nonisolated static let space = "chat-rows"
    /// How far below the foot of the chat's bar the line kept in place is: where its first
    /// row begins (`ChatHeader.contentGap`).
    static let line = ChatHeader.contentGap

    /// Where a row is down the chat, and how wide the chat's rows are.
    struct Row: Equatable {
        var top: CGFloat
        var height: CGFloat
        var width: CGFloat
    }

    /// What was at the line, and how far through it: nil for the chat's end.
    private struct Kept {
        var row: String?
        var through: CGFloat = 0
    }

    private var rows: [String: Row] = [:]
    private var width: CGFloat?
    /// How far down the chat what is in sight starts, which is what a scroll to a place
    /// goes by, and how far the end is from the foot of what is in sight.
    private var shown: CGFloat = 0
    private var fromEnd: CGFloat = 0
    private var kept: Kept?
    private var changes = 0
    /// Scrolls to a place down the chat, or to its end.
    var scroll: ((CGFloat?) -> Void)?
    /// The rows the chat has now.
    var ids: (() -> Set<String>)?

    /// The chat's width has just changed, and where it is scrolled is this keeper's to say.
    var isMoving: Bool { kept != nil }

    func placed(_ id: String, _ row: Row) {
        guard row.width > 0 else { return }
        if let width, abs(row.width - width) > 0.5 { begin() }
        width = row.width
        rows[id] = row
        if isMoving { settle() }
    }

    /// Where the chat is scrolled; `resized` when the room it has is of another width.
    func scrolled(shown: CGFloat, fromEnd: CGFloat, resized: Bool) {
        if resized { begin() }
        (self.shown, self.fromEnd) = (shown, fromEnd)
    }

    /// The person is scrolling, or something is brought into sight: where to is theirs to say.
    func letGo() {
        kept = nil
        changes += 1
    }

    private func begin() {
        // From before the first of a run of changes: those between are not where anyone was.
        if kept == nil {
            let keptAt = shown + Self.line
            if let ids = ids?() { rows = rows.filter { ids.contains($0.key) } }
            let at = rows.filter { $0.value.top <= keptAt }.max { $0.value.top < $1.value.top }
            if fromEnd < 80 {
                kept = Kept()
            } else if let at {
                kept = Kept(row: at.key, through: min(max((keptAt - at.value.top) / max(at.value.height, 1), 0), 1))
            } else {
                return
            }
        }
        settle()
    }

    private func settle() {
        changes += 1
        let change = changes
        Task {
            // Once as the rows come to their new heights, and again when they have come to
            // rest: a page in the chat says its height late.
            for wait in [40, 160, 400] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard change == changes, let kept else { return }
                guard let id = kept.row else {
                    scroll?(nil)
                    continue
                }
                guard let row = rows[id] else { return self.kept = nil }
                scroll?(max(0, row.top + kept.through * row.height - Self.line))
            }
            kept = nil
        }
    }
}

extension View {
    /// Says where this row is down the chat, for its place to be kept. As wide as the chat's
    /// rows all are, which a line of its own width would not be.
    func keepsPlace(_ id: String, in place: ScrollPlace) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: ScrollPlace.Row.self) {
            let frame = $0.frame(in: .named(ScrollPlace.space))
            return ScrollPlace.Row(top: frame.minY, height: frame.height, width: frame.width)
        } action: {
            place.placed(id, $0)
        }
    }
}
