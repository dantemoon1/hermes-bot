import SwiftUI

/// Render page content only. Never run actions, links, forms or embedded files.
actor ReplyPDFRenderer {
    static let shared = ReplyPDFRenderer()

    struct Page: Sendable {
        let image: CGImage
        let count: Int
    }

    func page(_ data: Data, number: Int, size: Int) -> Page? {
        guard !Task.isCancelled, data.count <= 15_000_000, data.starts(with: "%PDF-".utf8),
              let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider), document.isUnlocked,
              (1...2000).contains(document.numberOfPages),
              (1...document.numberOfPages).contains(number), let page = document.page(at: number) else { return nil }
        let bounds = page.getBoxRect(.cropBox)
        guard !bounds.isInfinite, !bounds.isNull, bounds.width >= 1, bounds.height >= 1,
              max(bounds.width, bounds.height) < 100_000 else { return nil }
        let rotate = page.rotationAngle % 180 != 0
        let scale = CGFloat(min(size, 2200)) / max(bounds.width, bounds.height)
        let width = Int((rotate ? bounds.height : bounds.width) * scale)
        let height = Int((rotate ? bounds.width : bounds.height) * scale)
        guard min(width, height) > 0, let ctx = CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(rect)
        ctx.scaleBy(x: scale, y: scale)
        let paper = CGRect(x: 0, y: 0, width: rotate ? bounds.height : bounds.width,
                           height: rotate ? bounds.width : bounds.height)
        ctx.concatenate(page.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true))
        ctx.drawPDFPage(page)
        guard let image = ctx.makeImage() else { return nil }
        return Page(image: image, count: document.numberOfPages)
    }
}

public struct ReplyPDF: View {
    @Environment(\.replyVisit) private var visit
    let name: String
    let theme: Theme
    let data: Data
    let save: () -> Void
    let saving: Bool
    let saved: Bool
    @State private var first: ReplyPDFRenderer.Page?
    @State private var unavailable = false
    @State private var reading = false
    @State private var exportAfterReading = false

    public init(name: String, theme: Theme, data: Data, saving: Bool, saved: Bool = false, save: @escaping () -> Void) {
        self.name = name
        self.theme = theme
        self.data = data
        self.saving = saving
        self.saved = saved
        self.save = save
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let first {
                Button { visit?.interact(); reading = true } label: {
                    Color.white.aspectRatio(max(1.5, CGFloat(first.image.width) / CGFloat(first.image.height)), contentMode: .fit)
                        .overlay(alignment: .top) {
                            Image(decorative: first.image, scale: 1).resizable().scaledToFit()
                                .fixedSize(horizontal: false, vertical: true)
                        }.clipped()
                }.buttonStyle(.plain).accessibilityLabel("Preview \(name)")
                Divider()
            } else if !unavailable {
                ProgressView().frame(height: 100)
            }
            HStack {
                Button { visit?.interact(); reading = true } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: name).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        Text(metadata).font(.caption).foregroundStyle(theme.secondaryText)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(first == nil)
                Button { visit?.interact(); save() } label: {
                    Image(systemName: saved ? "checkmark" : "square.and.arrow.down")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(saving).accessibilityLabel(saved ? "Saved" : "Save PDF")
            }.padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 7)
        }
        .frame(maxWidth: 440).background(theme.raised)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.hairline))
        .task {
            first = await ReplyPDFRenderer.shared.page(data, number: 1, size: 1100)
            unavailable = first == nil
        }
        .sheet(isPresented: $reading, onDismiss: {
            // Present the system export sheet only after the reader has closed.
            if exportAfterReading {
                exportAfterReading = false
                save()
            }
        }) {
            if let first {
                PDFReader(name: name, data: data, count: first.count) {
                    exportAfterReading = true
                    reading = false
                }
            }
        }
    }

    private var metadata: String {
        guard let first else { return unavailable ? "PDF · Preview unavailable" : "PDF" }
        let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        return "PDF · \(first.count) \(first.count == 1 ? "page" : "pages") · \(size)"
    }
}

private struct PDFReader: View {
    let name: String
    let data: Data
    let count: Int
    let save: () -> Void
    @State private var zoom = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { zoom.toggle() } label: {
                    Image(systemName: zoom ? "minus.magnifyingglass" : "plus.magnifyingglass")
                        .frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel(zoom ? "Zoom out" : "Zoom in")
                Button(action: save) {
                    Image(systemName: "square.and.arrow.down").frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Save PDF")
                Button("Done") { dismiss() }.frame(minHeight: 44)
            }.padding(.horizontal).padding(.vertical, 6)
            GeometryReader { geo in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(spacing: 12) {
                        ForEach(1...count, id: \.self) { number in
                            Paper(data: data, number: number)
                                .accessibilityLabel("Page \(number) of \(count)")
                        }
                    }
                    .frame(width: max(1, geo.size.width - 24) * (zoom ? 2 : 1))
                    .padding(12)
                    .onTapGesture(count: 2) { zoom.toggle() }
                }.background(Color.secondary.opacity(0.11))
            }
        }
        #if os(macOS)
        .frame(width: 580, height: 680)
        #endif
    }

    private struct Paper: View {
        let data: Data
        let number: Int
        @State private var page: ReplyPDFRenderer.Page?
        @State private var failed = false
        @State private var aspect: CGFloat = 0.77

        var body: some View {
            Color.white.aspectRatio(aspect, contentMode: .fit)
                .overlay {
                    if let page {
                        Image(decorative: page.image, scale: 1).resizable().scaledToFit()
                    } else if failed { Text("Preview unavailable").foregroundStyle(.black) }
                    else { ProgressView().tint(.gray) }
                }
                .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                .task {
                    let result = await ReplyPDFRenderer.shared.page(data, number: number, size: 1700)
                    guard !Task.isCancelled else { return }
                    if let result { aspect = CGFloat(result.image.width) / CGFloat(result.image.height) }
                    failed = result == nil
                    page = result
                }
                .onDisappear { page = nil }
        }
    }
}
