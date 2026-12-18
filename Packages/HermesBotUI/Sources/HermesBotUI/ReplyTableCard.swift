import Charts
import SwiftUI

/// Lives inside the existing reply bubble. The original table remains the
/// source of truth, including for search and clients without these views.
public struct ReplyTableCard: View {
    @Environment(\.replyVisit) private var visit
    private let format: ReplyPresentation
    private let columns: [String]
    private let rows: [[String]]
    private let theme: Theme
    private let picture: ((Int) -> AnyView)?
    @State private var expanded = false
    @Environment(\.dynamicTypeSize) private var typeSize

    public init?(_ format: ReplyPresentation, table: String, theme: Theme, picture: ((Int) -> AnyView)? = nil) {
        let data = ReplyFormat.rows(ofTable: table)
        guard !format.isAction, format.accepts(data) else { return nil }
        self.picture = picture
        self.format = format
        columns = data[0]
        rows = Array(data.dropFirst())
        self.theme = theme
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch format {
            case .compare:
                comparison
            case .trend:
                TrendCard(columns: columns, rows: rows, theme: theme)
            case .email, .schedule, .reservation, .purchase: EmptyView()
            case .metrics, .timeline, .places, .products:
                if let picture { illustrated(picture) } else { list }
            }
        }
        .font(.subheadline)
        .foregroundStyle(theme.text)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: 520, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
    }

    private static let defaultVisibleRows = 8

    private var visible: Range<Int> { 0..<(expanded ? rows.count : min(rows.count, Self.defaultVisibleRows)) }

    @ViewBuilder private var disclosure: some View {
        if rows.count > Self.defaultVisibleRows {
            ShowRows(count: rows.count, theme: theme, expanded: $expanded)
        }
    }

    private var comparison: some View {
        VStack(alignment: .leading, spacing: 10) {
            if columns.count == 3 && !typeSize.isAccessibilitySize {
                comparisonRow(columns, heading: true)
                Divider()
                ForEach(visible, id: \.self) { index in comparisonRow(rows[index], heading: false) }
            } else {
                ForEach(visible, id: \.self) { index in
                    if index != 0 { Divider() }
                    Text(verbatim: rows[index][0]).fontWeight(.semibold)
                    ForEach(1..<columns.count, id: \.self) { column in
                        LabeledContent {
                            Text(verbatim: rows[index][column])
                        } label: {
                            Text(verbatim: columns[column]).foregroundStyle(theme.secondaryText)
                        }
                    }
                }
            }
            disclosure
        }
    }

    private func comparisonRow(_ row: [String], heading: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            ForEach(row.indices, id: \.self) { i in
                Text(verbatim: heading && i == 0 && row[i].lowercased() == "feature" ? "" : row[i])
                    .fontWeight(heading ? .semibold : .regular)
                    .foregroundStyle(i == 0 ? theme.secondaryText : theme.text)
                    .frame(maxWidth: i == 0 ? 78 : .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(heading ? row.filter { !$0.isEmpty }.joined(separator: ", ") :
            "\(row[0]), \(columns[1]) \(row[1]), \(columns[2]) \(row[2])")
    }

    @ViewBuilder private func illustrated(_ picture: @escaping (Int) -> AnyView) -> some View {
        let pair = format == .products && rows.count == 2 && typeSize <= .xLarge
        if pair {
            HStack(alignment: .top, spacing: 10) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    VStack(alignment: .leading, spacing: 4) {
                        photo(picture(index), aspect: 0.88).padding(.bottom, 3)
                        Text(verbatim: row[0]).fontWeight(.semibold)
                        Text(verbatim: row[1]).monospacedDigit()
                        detail(row)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if rows.count > 1 && !typeSize.isAccessibilitySize {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(rows.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 8) {
                            photo(picture(index), aspect: format == .places ? 1.65 : 1.2)
                            entry(rows[index], index: index)
                        }.frame(width: format == .places ? 248 : 210)
                    }
                }.scrollTargetLayout()
            }.scrollTargetBehavior(.viewAligned).scrollIndicators(.hidden)
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { visit?.interact() }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(visible, id: \.self) { index in
                    photo(picture(index), aspect: 1.65)
                    entry(rows[index], index: index)
                }
                disclosure
            }
        }
    }

    private func photo(_ content: AnyView, aspect: CGFloat) -> some View {
        Color.clear.aspectRatio(aspect, contentMode: .fit)
            .overlay { content }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.hairline))
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(visible, id: \.self) { i in
                if i > 0 && format != .timeline { Divider() }
                entry(rows[i], index: i)
            }
            disclosure
        }
    }

    @ViewBuilder private func entry(_ row: [String], index: Int) -> some View {
        switch format {
        case .metrics:
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row[0]).foregroundStyle(theme.secondaryText)
                MetricSummary(row[1], detail: detailText(row))
            }.accessibilityElement(children: .combine)
        case .timeline:
            HStack(alignment: .top, spacing: 10) {
                VStack(spacing: 4) {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                    if index < visible.count - 1 {
                        Rectangle().fill(theme.hairline).frame(width: 2).padding(.bottom, -12)
                    }
                }.padding(.top, 5).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row[0]).font(.footnote).foregroundStyle(theme.secondaryText)
                    Text(verbatim: row[1]).fontWeight(.semibold)
                    detail(row)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        case .places:
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row[0]).fontWeight(.semibold)
                    Text(verbatim: row[1]).foregroundStyle(theme.secondaryText)
                    detail(row)
                }
                Spacer(minLength: 0)
                if let url = Self.mapSearch(row[1], name: row[0]) {
                    Link(destination: url) {
                        Image(systemName: "map").foregroundStyle(theme.unread)
                            .frame(width: 44, height: 44).background(theme.raised, in: Circle())
                    }.accessibilityLabel("Look up \(row[0]) in Maps")
                }
            }
        case .products:
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text(verbatim: row[0]).fixedSize()
                        Spacer()
                        Text(verbatim: row[1]).monospacedDigit().fixedSize()
                    }
                    VStack(alignment: .leading) { Text(verbatim: row[0]); Text(verbatim: row[1]) }
                }.fontWeight(.semibold)
                detail(row)
            }
        default: EmptyView()
        }
    }

    private func detailText(_ row: [String]) -> String? {
        row.count > 2 && !row[2].isEmpty ? row[2] : nil
    }

    @ViewBuilder private func detail(_ row: [String]) -> some View {
        if let text = detailText(row) { Text(verbatim: text).foregroundStyle(theme.secondaryText).font(.footnote) }
    }

    static func mapSearch(_ address: String, name: String) -> URL? {
        let query = address.localizedCaseInsensitiveContains(name) ? address : name + ", " + address
        var search = URLComponents(string: "https://maps.apple.com/")
        search?.queryItems = [URLQueryItem(name: "q", value: query)]
        return search?.url
    }
}

private struct ShowRows: View {
    @Environment(\.replyVisit) private var visit
    let count: Int
    let theme: Theme
    @Binding var expanded: Bool

    var body: some View {
        Button {
            visit?.interact()
            expanded.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(expanded ? "Show less" : "Show all \(count)")
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(theme.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct TrendCard: View {
    @Environment(\.replyVisit) private var visit
    let columns: [String]
    let rows: [[String]]
    let theme: Theme
    @State private var selected: Double?
    @State private var showValues = false

    var body: some View {
        // The parser has already validated every value. Keep a zero baseline
        // for negative and mixed data as well as the all-zero case.
        let values = rows.map { ReplyPresentation.number($0[1])! }
        let peak = values.indices.max { values[$0] < values[$1] } ?? 0
        let index = selected.map { Int(max(0, min($0.rounded(), Double(rows.count - 1)))) } ?? peak
        let low = min(0, values.min() ?? 0)
        let high = max(0, values[peak])
        let last = Double(rows.count - 1)
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: columns[1]).foregroundStyle(theme.secondaryText)
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: rows[index][1]).font(.title.bold()).monospacedDigit()
                Text(verbatim: (selected == nil ? "Peak · " : "") + rows[index][0])
                    .foregroundStyle(theme.secondaryText)
            }
            Chart(rows.indices, id: \.self) { i in
                BarMark(x: .value(columns[0], Double(i)), y: .value(columns[1], values[i]),
                        width: .fixed(min(24, 170 / CGFloat(rows.count))))
                    .cornerRadius(4)
                    .foregroundStyle(theme.unread.opacity(index == i ? 1 : 0.48))
                    .accessibilityLabel(rows[i][0])
                    .accessibilityValue(rows[i][1])
            }
            .chartXScale(domain: -0.5...(last + 0.5))
            .chartYScale(domain: (low * 1.06)...(high == low ? 1 : high * 1.06))
            .chartXAxis(.hidden)
            .chartPlotStyle { plot in
                plot.overlay(alignment: .bottom) {
                    GeometryReader { area in
                        let inset = max(16, area.size.width / CGFloat(2 * rows.count))
                        ForEach([0, rows.count - 1], id: \.self) { i in
                            Text(verbatim: rows[i][0])
                                .lineLimit(1)
                                .frame(width: min(2 * inset, area.size.width / 2))
                                .position(x: i == 0 ? inset : area.size.width - inset, y: 12)
                        }
                    }
                    .frame(height: 0)
                    .font(.caption2)
                    .foregroundStyle(theme.secondaryText)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .chartYAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
            .chartXSelection(value: $selected)
            .onChange(of: selected) { _, value in
                if value != nil { visit?.interact() }
            }
            .frame(height: 118)
            .padding(.bottom, 22)
            if showValues {
                ForEach(rows.indices, id: \.self) { i in
                    LabeledContent { Text(verbatim: rows[i][1]).monospacedDigit() }
                    label: { Text(verbatim: rows[i][0]) }
                }
            }
            ShowRows(count: rows.count, theme: theme, expanded: $showValues)
        }
    }
}
