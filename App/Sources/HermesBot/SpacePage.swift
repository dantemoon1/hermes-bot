import HermesBotCore
import HermesBotUI
import SwiftUI
import WebKit

/// Only pixels survive navigation. A new account, bookmark, appearance or width
/// must not inherit another view's picture.
@MainActor
final class SpacePreviews {
    struct Key: Equatable {
        let roster: ObjectIdentifier
        let load: Int
        let panel: SpacePanel
        let scheme: ColorScheme
        let width: CGFloat
        let card: Bool
        var id: NSString { ((card ? "card" : "detail") + panel.id) as NSString }
    }

    final class Preview {
        let key: Key
        let image: NSImage
        let clipped: Bool

        init(key: Key, image: NSImage, clipped: Bool) {
            self.key = key
            self.image = image
            self.clipped = clipped
        }
    }

    private let images = NSCache<NSString, Preview>()
    let renders = SpaceRenderQueue()

    init() {
        images.countLimit = 32
        images.totalCostLimit = 36 * 1024 * 1024
    }

    func preview(_ key: Key) -> Preview? {
        guard let value = images.object(forKey: key.id), value.key == key else { return nil }
        return value
    }

    func save(_ value: Preview) {
        guard let pixels = value.image.representations.first else { return }
        images.setObject(value, forKey: value.key.id, cost: pixels.pixelsWide * pixels.pixelsHigh * 4)
    }

    func clear() { images.removeAllObjects() }
}

@MainActor
final class SpaceCapture {
    weak var view: WKWebView?

    func picture(height: CGFloat) async -> NSImage? {
        guard let view, view.window != nil, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        let options = WKSnapshotConfiguration()
        options.rect = CGRect(x: 0, y: 0, width: view.bounds.width, height: min(view.bounds.height, height))
        options.afterScreenUpdates = true
        return try? await view.takeSnapshot(configuration: options)
    }
}

/// A visible bookmark reads only its own file. The compact page becomes an
/// image after painting. The full page stays interactive until it is dismissed.
struct SpacePage: View {
    let roster: RosterModel
    let panel: SpacePanel
    let previews: SpacePreviews
    let card: Bool
    let active: Bool
    let refresh: Int

    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scene
    @State private var visible = false
    @State private var width: CGFloat = 0
    @State private var source: String?
    @State private var revision = 0
    @State private var failed = false
    @State private var ended = false
    @State private var missing = false
    @State private var height: CGFloat?
    @State private var painted = false
    @State private var picture: SpacePreviews.Preview?
    @State private var admitted: Paint?
    private struct Paint: Equatable {
        let key: SpacePreviews.Key
        let revision: Int
    }
    @State private var capture = SpaceCapture()
    @State private var store: WKWebsiteDataStore?
    @State private var rules: WKContentRuleList?

    private var viewing: Bool { active && scene == .active && (!card || visible) }
    private var key: SpacePreviews.Key {
        .init(roster: ObjectIdentifier(roster), load: roster.loadCount, panel: panel,
              scheme: scheme, width: width, card: card)
    }
    private struct Read: Equatable {
        let panel: SpacePanel
        let load: Int
        let refresh: Int
        let recoveries: Int
    }
    private struct Frame: Equatable {
        let key: SpacePreviews.Key
        let revision: Int
        let height: CGFloat?
    }

    var body: some View {
        let current = picture?.key == key ? picture : nil
        let copy = current ?? previews.preview(key)
        let full = height ?? copy?.image.size.height ?? 190
        let shown = card ? min(full, 280) : full
        let paint = Paint(key: key, revision: revision)
        let needsCard = card && viewing && width > 0 && !ended && source != nil && current == nil
        let live = card ? needsCard && admitted == paint : viewing && !ended
        let cover = !live || !painted ? copy : nil
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .top) {
                Theme(scheme).raised
                if live, let source, let store, let rules {
                    PageFrame(html: PageKeeping.document(source, scheme: scheme, space: card ? .card : .detail),
                              rules: rules, store: store, space: capture) { event in
                        switch event {
                        case .height(let value): height = value
                        case .partMissing: missing = true
                        case .ended: ended = true
                        }
                    }
                    .frame(height: full)
                    .id(revision)
                    .task(id: Frame(key: key, revision: revision, height: height)) {
                        guard height != nil, width > 0 else { return }
                        // Give WebKit a paint after it receives its measured frame.
                        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                        let image = await capture.picture(height: shown)
                        guard !Task.isCancelled else { return }
                        if let image {
                            let result = SpacePreviews.Preview(key: key, image: image, clipped: full > shown)
                            if !missing { previews.save(result) }
                            if card {
                                // Never replace a complete saved copy with a partial page.
                                picture = missing ? copy ?? result : result
                            }
                        } else if card {
                            ended = true
                        }
                        painted = true
                    }
                }
                if let cover {
                    Image(nsImage: cover.image).resizable().frame(height: cover.image.size.height)
                        .background(Theme(scheme).raised)
                } else if ended || (failed && source == nil) {
                    Text(verbatim: panel.title).font(.headline).lineLimit(2).padding().frame(maxHeight: .infinity)
                } else if !painted {
                    ProgressView().controlSize(.small).frame(maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity).frame(height: cover?.image.size.height ?? shown, alignment: .top)
            .clipped()
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    if cover?.clipped ?? (full > shown) {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 36)
                    }
                }
            }
            .clipShape(.rect(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme(scheme).bubbleEdge))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            if ended || (failed && roster.connectionIssue == nil) {
                Text(copy != nil || (source != nil && !ended) ? "Couldn’t refresh. Showing the last copy." : "Couldn’t open this Space.")
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 6)
            } else if missing {
                Text("Some parts of this Space are unavailable.").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .task(id: needsCard ? paint : nil) {
            guard needsCard else { return }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            await previews.renders.render {
                guard let closed = PageKeeping.closedStore() else { ended = true; return }
                store = closed
                admitted = paint
                defer {
                    if admitted == paint { admitted = nil; store = nil }
                }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                if picture == nil { ended = true }
            }
        }
        .onChange(of: key) {
            picture = nil
            painted = false
        }
        .task(id: viewing ? Read(panel: panel, load: roster.loadCount, refresh: refresh, recoveries: roster.recoveries) : nil) {
            guard viewing else {
                source = nil
                store = nil
                painted = false
                picture = nil
                height = nil
                return
            }
            let load = roster.loadCount
            repeat {
                do {
                    let html = try await roster.panelSource(panel, in: load)
                    try Task.checkCancellation()
                    failed = false
                    if source != html || ended || (missing && !card) {
                        guard PageKeeping.canKeepIn, let rules = await PageKeeping.rules.value else { ended = true; return }
                        try Task.checkCancellation()
                        painted = false
                        picture = nil
                        height = nil
                        missing = false
                        ended = false
                        self.rules = rules
                        if !card {
                            guard let store = PageKeeping.closedStore() else { ended = true; return }
                            self.store = store
                        }
                        source = html
                        revision += 1
                    } else if card && !missing {
                        // Local clocks can change even when the source hasn't.
                        picture = nil
                        revision += 1
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    failed = true
                }
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            } while !Task.isCancelled
        }
    }
}
