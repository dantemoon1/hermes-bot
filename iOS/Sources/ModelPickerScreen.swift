import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Choosing the model a bot runs on, as a sheet: a search field over the models of the
/// providers its gateway is signed in to, featured ones first. The Mac's picker, with a
/// tap where the Mac has the pointer and the arrow keys.
struct ModelPickerScreen: View {
    let options: ModelOptions
    let current: ModelChoice?
    let choose: (ModelChoice) -> Void
    @State private var query = ""
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    private var total: Int { options.providers.reduce(0) { $0 + $1.models.count } }

    var body: some View {
        let theme = Theme(scheme)
        let sections = ModelList.sections(options, query: query)
        let rows = sections.flatMap(\.rows)
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        // Ticked once, where it first comes: a second tick below reads as a second choice.
        let ticked = rows.first { $0.choice == current }?.id
        // Words typed light the first found, which Return chooses.
        let first = words.isEmpty ? nil : rows.first
        NavigationStack {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if rows.isEmpty {
                            Text("No models found")
                                .font(.system(size: 15))
                                .foregroundStyle(theme.secondaryText)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 32)
                        }
                        ForEach(sections) { section in
                            HStack {
                                Text(verbatim: section.title)
                                Spacer()
                                if let count = section.count { Text("\(count)").monospacedDigit() }
                            }
                            .font(.system(size: 14))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 16)
                            .padding(.top, 18)
                            .padding(.bottom, 6)
                            ForEach(section.rows) { row in
                                self.row(row, isTicked: row.id == ticked, isLit: row == first, words: words, theme)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 16)
                }
                .scrollDismissesKeyboard(.immediately)
                .onAppear {
                    // Opens on the bot's own model, in sight.
                    if let ticked { scroller.scrollTo(ticked, anchor: .center) }
                }
                .onChange(of: query) {
                    // The first found, brought into sight; with nothing typed, the bot's own.
                    let typed = !query.split(whereSeparator: \.isWhitespace).isEmpty
                    let rows = ModelList.sections(options, query: query).flatMap(\.rows)
                    if let id = (typed ? rows.first : rows.first { $0.choice == current } ?? rows.first)?.id {
                        scroller.scrollTo(id, anchor: typed ? .top : .center)
                    }
                }
            }
            .background(theme.canvas)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(total) models")
            // Return takes the lit row; with nothing typed, the bot's own, as on the Mac.
            .onSubmit(of: .search) {
                if let row = first ?? rows.first(where: { $0.id == ticked }) ?? rows.first { choose(row.choice) }
            }
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private func row(_ row: ModelList.Row, isTicked: Bool, isLit: Bool, words: [String], _ theme: Theme) -> some View {
        Button { choose(row.choice) } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .opacity(isTicked ? 1 : 0)
                    .frame(width: 18)
                Text(Self.marked(row.choice.model, words: words))
                    .font(.system(size: 17))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if !row.detail.isEmpty {
                    Text(verbatim: row.detail)
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 46)
            .background(theme.chosen.opacity(isLit ? 1 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .id(row.id)
        .accessibilityLabel(row.detail.isEmpty ? row.choice.model : "\(row.choice.model), \(row.detail)")
        .accessibilityAddTraits(isTicked ? .isSelected : [])
    }

    /// The model's name with the words typed in it in bold, as found.
    static func marked(_ model: String, words: [String]) -> AttributedString {
        var text = AttributedString(model)
        for word in words {
            guard let found = model.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]),
                  let start = AttributedString.Index(found.lowerBound, within: text),
                  let end = AttributedString.Index(found.upperBound, within: text)
            else { continue }
            text[start..<end].font = .system(size: 17, weight: .semibold)
        }
        return text
    }
}
