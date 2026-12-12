import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Search in the wide layout: the Mac's palette, a panel near the top of the window over
/// what was showing. Bots with the group chats after them, then regular chats, then what
/// the app can do just now. One row is lit: the arrow keys or the pointer move it, Return
/// does it, and a tap does any. Escape, ⌘K again or a tap outside closes it.
struct SearchPalette: View {
    let roster: RosterModel
    @Binding var query: String
    let offer: Palette.Offer
    /// Closes the palette and does what was chosen, if anything was. The one way out.
    let finish: (PaletteItem?) -> Void
    @State private var chosenID: PaletteItem.ID?
    /// How tall the rows are together, for a panel no taller than they need.
    @State private var rowsHeight: CGFloat = 0
    /// Whether there are rows past the top and the foot of those in sight.
    @State private var goesOn = [false, false]
    /// Counts the arrow keys' steps, each of which brings its row into sight.
    @State private var keySteps = 0
    @FocusState private var isSearching: Bool
    @Environment(\.colorScheme) private var scheme

    private typealias Found = (bots: [PaletteItem], chats: [PaletteItem], actions: [PaletteItem])

    private var found: Found { roster.found(for: query, offer: offer) }

    private func ordered(_ found: Found) -> [PaletteItem] { found.bots + found.chats + found.actions }

    var body: some View {
        let theme = Theme(scheme)
        let found = found
        let all = ordered(found)
        let chosen = Palette.chosen(chosenID, in: all)
        GeometryReader { window in
            // Near the top, as on the Mac, and nearer where the keyboard leaves less room.
            let top = min(max(window.size.height * 0.14, 12), 120)
            ZStack(alignment: .top) {
                Color.black.opacity(theme.isDark ? 0.5 : 0.2)
                    .ignoresSafeArea()
                    .onTapGesture { finish(nil) }
                    .accessibilityElement()
                    .accessibilityLabel("Close")
                    .accessibilityAddTraits(.isButton)
                    .accessibilitySortPriority(-1)
                panel(found, all, chosen, rows: max(0, min(window.size.height - top - Self.fieldHeight - 24, 480)), theme)
                    .frame(width: max(0, min(560, window.size.width - 48)))
                    .padding(.top, top)
            }
            .frame(maxWidth: .infinity)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { finish(nil) }
        // What is lit is held by name from the start: otherwise a bot arriving above it would
        // take the light, and Return with it.
        .onAppear {
            chosenID = all.first?.id
            isSearching = true
        }
        // Unfolded with the phone's card open, which takes the caret with it as it goes.
        .task {
            guard Wide.presentsAnything else { return }
            for _ in 0..<20 {
                guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
                if !Wide.presentsAnything { return isSearching = true }
            }
        }
        .onChange(of: query) { chosenID = ordered(self.found).first?.id }
        .onChange(of: all.map(\.id)) { _, ids in
            if !ids.contains(where: { $0 == chosenID }) { chosenID = ids.first }
        }
    }

    private static let fieldHeight: CGFloat = 58
    private static let foot: CGFloat = 12
    private static let head: CGFloat = 12
    private static let top = "top"

    private func panel(_ found: Found, _ all: [PaletteItem], _ chosen: PaletteItem?, rows: CGFloat, _ theme: Theme) -> some View {
        VStack(spacing: 0) {
            field(all, chosen, theme)
            if all.isEmpty {
                Text(roster.isSearchingRegularChats ? "Searching…" : "Nothing found")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            } else {
                ScrollViewReader { scroller in
                    ScrollView {
                        results(found, chosen, theme)
                            .id(Self.top)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    // Room for the fades, which a row brought into sight stops short of.
                    .safeAreaPadding(.top, Self.head)
                    .safeAreaPadding(.bottom, Self.foot)
                    .frame(height: min(rowsHeight + Self.head + Self.foot, rows))
                    // Rows past either end fade out there.
                    .onScrollGeometryChange(for: [Bool].self) {
                        [$0.contentOffset.y + $0.contentInsets.top > 4, $0.contentSize.height - $0.bounds.maxY > 4]
                    } action: { goesOn = $1 }
                    .overlay(alignment: .top) { fade(from: .top, goesOn[0], theme) }
                    .overlay(alignment: .bottom) { fade(from: .bottom, goesOn[1], theme) }
                    .onChange(of: query) { scroller.scrollTo(Self.top, anchor: .top) }
                    // Not for the pointer, whose row would move from under it.
                    .onChange(of: keySteps) { if let chosenID { scroller.scrollTo(chosenID) } }
                    .onChange(of: rows) { if keySteps > 0, let chosenID { scroller.scrollTo(chosenID) } }
                }
            }
        }
        .background(theme.control, in: RoundedRectangle(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.hairline))
        // One shadow, under the panel as a whole.
        .compositingGroup()
        .shadow(color: .black.opacity(0.25), radius: 30, y: 10)
    }

    private func fade(from edge: UnitPoint, _ shows: Bool, _ theme: Theme) -> some View {
        LinearGradient(colors: [theme.control, theme.control.opacity(0)], startPoint: edge, endPoint: edge == .top ? .bottom : .top)
            .frame(height: 20)
            .opacity(shows ? 1 : 0)
            .allowsHitTesting(false)
    }

    private func field(_ all: [PaletteItem], _ chosen: PaletteItem?, _ theme: Theme) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17))
                .foregroundStyle(theme.secondaryText)
            TextField("Search Bots, Chats, Settings…", text: $query)
                .font(.system(size: 19))
                .foregroundStyle(theme.text)
                .focused($isSearching)
                .submitLabel(.go)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { if let chosen { finish(chosen) } }
                .onKeyPress(.downArrow) { move(1, in: all) }
                .onKeyPress(.upArrow) { move(-1, in: all) }
                .onKeyPress(.escape) {
                    finish(nil)
                    return .handled
                }
                .accessibilityLabel("Search")
            if roster.isSearchingRegularChats { ProgressView().controlSize(.small) }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
                .padding(.trailing, -13)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: Self.fieldHeight)
    }

    private func move(_ step: Int, in all: [PaletteItem]) -> KeyPress.Result {
        chosenID = Palette.step(step, from: chosenID, in: all)?.id
        keySteps += 1
        return .handled
    }

    private func results(_ found: Found, _ chosen: PaletteItem?, _ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            section("Bots", found.bots, isFirst: true, chosen, theme)
            section("Chats", found.chats, isFirst: found.bots.isEmpty, chosen, theme)
            section("Actions", found.actions, isFirst: found.bots.isEmpty && found.chats.isEmpty, chosen, theme)
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [PaletteItem], isFirst: Bool, _ chosen: PaletteItem?, _ theme: Theme) -> some View {
        if !items.isEmpty {
            Text(title)
                .font(.footnote)
                .foregroundStyle(theme.secondaryText)
                .padding(.leading, 12)
                .padding(.top, isFirst ? 0 : 16)
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
            ForEach(items) { row($0, isChosen: $0 == chosen, theme) }
        }
    }

    private func row(_ item: PaletteItem, isChosen: Bool, _ theme: Theme) -> some View {
        Button { finish(item) } label: {
            HStack(spacing: 12) {
                SearchFace(item: item, roster: roster, side: 32, ground: isChosen ? theme.chosen : theme.control)
                if let line = SearchLine(item, roster: roster, query: query, offer: offer) {
                    let preview = line.preview.trimmingCharacters(in: .whitespacesAndNewlines)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: line.title)
                            .font(.callout.weight(line.kind == nil ? .regular : .medium))
                            .foregroundStyle(theme.text)
                        if !preview.isEmpty {
                            Text(verbatim: preview)
                                .font(.subheadline)
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                    .lineLimit(1)
                    Spacer(minLength: 8)
                    if let dot = line.dot {
                        Circle().fill(theme.unread).frame(width: 8, height: 8)
                            .padding(.trailing, 4)
                            .accessibilityLabel(dot)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(theme.chosen.opacity(isChosen ? 1 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        // The pointer chooses as the arrow keys do, so there is only ever one lit row.
        .onHover { if $0 { chosenID = item.id } }
        .id(item.id)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
