import SwiftUI

/// One disclosure in the same place as the ordinary activity line.
public struct TeamActivity: View {
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let detail: String
        public let answered: Bool
        public let queued: Bool
        public let id: String?
        public let face: AvatarLook?

        public init(name: String, detail: String, answered: Bool, queued: Bool, id: String?, face: AvatarLook?) {
            self.name = name
            self.detail = detail
            self.answered = answered
            self.queued = queued
            self.id = id
            self.face = face
        }
    }

    let entries: [Entry]
    let open: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false

    public init(_ entries: [Entry], open: @escaping (String) -> Void) {
        self.entries = entries
        self.open = open
    }

    private var summary: String {
        if entries.count == 1 { return entries[0].detail }
        let distinct = Set(entries.map(\.name)).count == entries.count
        if distinct && entries.allSatisfy(\.answered) {
            return entries.count == 2 ? "\(entries[0].name) and \(entries[1].name) answered" : "\(entries.count) bots answered"
        }
        if distinct && entries.allSatisfy(\.queued) {
            return entries.count == 2 ? "Queued for \(entries[0].name) and \(entries[1].name)" : "Queued for \(entries.count) bots"
        }
        if entries.count == 2 { return entries.map(\.detail).joined(separator: " · ") }
        return "\(entries.filter(\.answered).count) of \(entries.count) requests answered"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    let faces = entries.compactMap(\.face)
                    if !faces.isEmpty {
                        HStack(spacing: -3) {
                            ForEach(Array(faces.prefix(3).enumerated()), id: \.offset) { _, face in
                                BotAvatar(face, size: 18)
                            }
                        }.accessibilityHidden(true)
                    }
                    Text(verbatim: summary).multilineTextAlignment(.leading)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold)).accessibilityHidden(true)
                }
                .frame(minHeight: rowHeight).contentShape(Rectangle())
            }.accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    Button {
                        if let id = entry.id { open(id) }
                    } label: {
                        HStack(spacing: 7) {
                            if let face = entry.face { BotAvatar(face, size: 21) }
                            Text(verbatim: entry.detail).multilineTextAlignment(.leading)
                            if entry.id != nil { Image(systemName: "chevron.right").font(.caption2) }
                        }.frame(minHeight: rowHeight).contentShape(Rectangle())
                    }.disabled(entry.id == nil)
                }
            }
        }
        .font(.system(size: 13)).foregroundStyle(Theme(scheme).secondaryText).buttonStyle(.plain)
    }

    private var rowHeight: CGFloat {
        #if os(iOS)
        44
        #else
        26
        #endif
    }
}
