import Charts
import SwiftUI

/// Shared chrome for trusted cards. The feature that owns the request still
/// owns every control, deadline, permission and completion state.
public struct ReplySurface<Content: View>: View {
    let theme: Theme
    let width: CGFloat
    let content: Content

    public init(_ theme: Theme, width: CGFloat = .infinity, @ViewBuilder content: () -> Content) {
        self.theme = theme
        self.width = width
        self.content = content()
    }

    public var body: some View {
        #if os(macOS)
        let shape = RoundedRectangle(cornerRadius: 15)
        let edge = theme.hairline
        #else
        let shape = RoundedRectangle(cornerRadius: 20)
        let edge = theme.bubbleEdge
        #endif
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(14)
            .frame(maxWidth: width, alignment: .leading)
            .background(theme.bubble, in: shape)
            .overlay(shape.strokeBorder(edge))
    }
}

public struct MetricSummary: View {
    let value: String
    let detail: String?

    public init(_ value: String, detail: String? = nil) {
        self.value = value
        self.detail = detail
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: value).font(.title2.bold()).monospacedDigit()
            if let detail {
                Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

/// Keep the holes in a series. An unrecorded day isn't a zero.
public struct ReplyBars: View {
    let values: [Double?]
    let accent: Color
    let previous: Int

    public init(_ values: [Double?], accent: Color, previous: Int = 0) {
        self.values = values
        self.accent = accent
        self.previous = previous
    }

    public var body: some View {
        Chart(values.indices, id: \.self) { day in
            if let amount = values[day] {
                BarMark(x: .value("Period", Double(day)), y: .value("Value", amount),
                        width: .fixed(5))
                    .cornerRadius(3)
                    .foregroundStyle(day < previous ? Color.secondary.opacity(0.45) : accent)
            }
        }
        .chartXScale(domain: -0.5...max(0.5, Double(values.count) - 0.5))
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .frame(height: 44).accessibilityHidden(true)
    }
}

public struct ReplyPicture: View {
    let image: Image
    let path: String
    let tile: Bool
    let theme: Theme
    let width: CGFloat
    let height: CGFloat

    public init(image: Image, path: String, tile: Bool, theme: Theme, width: CGFloat, height: CGFloat) {
        self.image = image
        self.path = path
        self.tile = tile
        self.theme = theme
        self.width = width
        self.height = height
    }

    public var body: some View {
        if tile {
            GeometryReader { geo in
                let fill = ["jpg", "jpeg", "heic"].contains((path as NSString).pathExtension.lowercased())
                image.resizable().aspectRatio(contentMode: fill ? .fill : .fit)
                    .padding(fill ? 0 : 8)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }.background(theme.raised).contentShape(Rectangle())
        } else {
            image.resizable().scaledToFit().frame(maxWidth: width, maxHeight: height)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.hairline))
        }
    }
}

/// The fourth tile reveals the rest inline. Only images on screen are fetched.
public struct ReplyGallery<Picture: View>: View {
    @Environment(\.replyVisit) private var visit
    let paths: [String]
    let picture: (String) -> Picture
    @State private var expanded = false

    public init(paths: [String], @ViewBuilder picture: @escaping (String) -> Picture) {
        self.paths = paths
        self.picture = picture
    }

    public var body: some View {
        VStack(spacing: 4) {
            if paths.count == 3 {
                Color.clear.aspectRatio(1.5, contentMode: .fit).overlay {
                    GeometryReader { geo in
                        HStack(spacing: 4) {
                            tile(0).frame(width: geo.size.width * 0.59)
                            VStack(spacing: 4) { tile(1); tile(2) }
                        }
                    }
                }
            } else {
                let count = expanded ? paths.count : min(paths.count, 4)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible())], spacing: 4) {
                    ForEach(0..<count, id: \.self) { index in
                        Color.clear.aspectRatio(1, contentMode: .fit).overlay { tile(index) }
                    }
                }
            }
            if expanded {
                Button("Show less") { expanded = false }.frame(minHeight: 44).buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 480)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func tile(_ index: Int) -> some View {
        let more = paths.count - 4
        let overflow = index == 3 && more > 0 && !expanded
        return picture(paths[index]).id(paths[index])
            .allowsHitTesting(!overflow).accessibilityHidden(overflow)
            .overlay {
                if overflow {
                    Button { visit?.interact(); expanded = true } label: {
                        Text("+\(more)").font(.title2.weight(.semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.46))
                    }.buttonStyle(.plain).accessibilityLabel("Show \(more) more images")
                }
            }.clipped()
    }
}

/// Only the owner of a completed operation can supply Undo. There is no
/// equivalent Markdown marker.
public struct ReplyReceipt: View {
    let theme: Theme
    let symbol: String
    let status: String
    let title: String
    let removed: Bool
    let undo: (() -> Void)?

    public init(_ theme: Theme, symbol: String, status: String, title: String,
                removed: Bool = false, undo: (() -> Void)? = nil) {
        self.theme = theme
        self.symbol = symbol
        self.status = status
        self.title = title
        self.removed = removed
        self.undo = undo
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: status).font(.footnote)
                Text(verbatim: title).font(.subheadline.weight(.medium))
                    .strikethrough(removed).foregroundStyle(removed ? theme.secondaryText : theme.text)
            }
            Spacer(minLength: 0)
            if let undo, !removed {
                Button(action: undo) {
                    Text("Undo").font(.subheadline.weight(.medium)).foregroundStyle(theme.text)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(theme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .frame(minHeight: 44).foregroundStyle(theme.secondaryText)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
    }
}

/// A tap on a tile belongs to the containing gallery, place or product.
public struct ReplyImageButton<Content: View>: View {
    @Environment(\.replyVisit) private var visit
    let action: () -> Void
    let content: Content

    public init(action: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.action = action
        self.content = content()
    }

    public var body: some View {
        Button { visit?.interact(); action() } label: { content }
    }
}
