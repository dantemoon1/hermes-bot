import CryptoKit
import HermesBotCore
import HermesBotUI
import HermesKit
import ImageIO
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// Bounded LRU memory cache plus atomic disk cache scoped to a gateway installation.
/// Survives app backgrounding (unlike `NSCache`, which iOS purges on background entry)
/// and cold app relaunches, trimming memory only on real memory warnings or scope switches.
@Observable @MainActor
final class SpacePreviews {
    struct Key: Equatable {
        let roster: ObjectIdentifier
        let load: Int
        let panel: SpacePanel
        let width: CGFloat
        let scheme: ColorScheme
        let typeSize: DynamicTypeSize

        var roundedWidth: Int { Int(width.rounded()) }
        var schemeTag: String { scheme == .dark ? "dark" : "light" }
        var typeSizeTag: String { String(describing: typeSize) }
        var previewDiskKey: String { "\(panel.id)|\(roundedWidth)|\(schemeTag)|\(typeSizeTag)" }
    }

    final class Document {
        let key: Key
        let html: String
        let id: UUID

        init(key: Key, html: String, id: UUID = UUID()) {
            self.key = key
            self.html = html
            self.id = id
        }
    }

    final class Preview {
        let key: Key
        let image: UIImage
        let height: CGFloat
        let clipped: Bool
        let documentID: UUID
        let rendered: ContinuousClock.Instant
        let renderedAt: Date

        init(
            key: Key,
            image: UIImage,
            height: CGFloat,
            clipped: Bool,
            documentID: UUID = UUID(),
            rendered: ContinuousClock.Instant = .now,
            renderedAt: Date = .now
        ) {
            self.documentID = documentID
            self.key = key
            self.image = image
            self.height = height
            self.clipped = clipped
            self.rendered = rendered
            self.renderedAt = renderedAt
        }
    }

    private struct BoundedLRU<Value> {
        let countLimit: Int
        let totalCostLimit: Int
        private var entries: [String: (value: Value, cost: Int)] = [:]
        private var order: [String] = []
        private var totalCost = 0

        mutating func get(_ key: String) -> Value? {
            guard let entry = entries[key] else { return nil }
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
                order.append(key)
            }
            return entry.value
        }

        mutating func set(_ value: Value, forKey key: String, cost: Int) {
            let safeCost = max(0, cost)
            if let existing = entries.removeValue(forKey: key) {
                totalCost -= existing.cost
                if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
            }
            entries[key] = (value, safeCost)
            order.append(key)
            totalCost += safeCost
            while (entries.count > countLimit || totalCost > totalCostLimit), order.count > 1 {
                let oldest = order.removeFirst()
                if let removed = entries.removeValue(forKey: oldest) {
                    totalCost -= removed.cost
                }
            }
        }

        mutating func removeAll() {
            entries.removeAll()
            order.removeAll()
            totalCost = 0
        }
    }

    @ObservationIgnored private var images = BoundedLRU<Preview>(countLimit: 24, totalCostLimit: 28 * 1024 * 1024)
    @ObservationIgnored private var documents = BoundedLRU<Document>(countLimit: 16, totalCostLimit: 5 * 1024 * 1024)
    @ObservationIgnored private var missedDocuments: Set<String> = []
    @ObservationIgnored private var missedPreviews: Set<String> = []
    private(set) var diskScope: String?
    @ObservationIgnored private let disk: SpaceDiskCache?
    @ObservationIgnored nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?
    @ObservationIgnored let renders = SpaceRenderQueue()

    init(cacheDirectory: URL? = SpaceDiskCache.defaultDirectory()) {
        disk = cacheDirectory.map { SpaceDiskCache(baseURL: $0) }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clearMemory()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    /// Binds persistence to a stable gateway+account scope (nil disables disk I/O).
    /// Changing scope clears in-memory entries so previous-gateway content can never leak across scopes.
    func setScope(_ scope: String?) {
        let normalized = scope?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = (normalized?.isEmpty == false) ? normalized : nil
        guard next != diskScope else { return }
        diskScope = next
        clearMemory()
    }

    func clearDisk(for scope: String) {
        disk?.clearScope(scope)
        if diskScope == scope {
            clearMemory()
        }
    }

    func preview(for key: Key) -> Preview? {
        if let value = images.get(key.panel.id), value.key == key {
            return value
        }
        guard let scope = diskScope, let disk else { return nil }
        let missKey = key.previewDiskKey
        if missedPreviews.contains(missKey) { return nil }
        guard let restored = disk.loadPreview(scope: scope, key: key) else {
            missedPreviews.insert(missKey)
            return nil
        }
        let cost = restored.image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        images.set(restored, forKey: key.panel.id, cost: cost)
        return restored
    }

    func save(_ preview: Preview) {
        guard let cgImage = preview.image.cgImage else { return }
        images.set(preview, forKey: preview.key.panel.id, cost: cgImage.bytesPerRow * cgImage.height)
        missedPreviews.remove(preview.key.previewDiskKey)
        if let scope = diskScope, let disk {
            let meta = SpaceDiskCache.PreviewMeta(
                panelID: preview.key.panel.id,
                width: preview.key.roundedWidth,
                scheme: preview.key.schemeTag,
                typeSize: preview.key.typeSizeTag,
                height: preview.height,
                clipped: preview.clipped,
                documentID: preview.documentID,
                scale: preview.image.scale,
                renderedAt: preview.renderedAt
            )
            disk.savePreview(scope: scope, key: preview.key, cgImage: cgImage, meta: meta)
        }
    }

    // The same self-contained file supplies both sizes. Only pixels depend on
    // the current appearance, type size and width.
    func document(for key: Key) -> Document? {
        if let copy = documents.get(key.panel.id),
           copy.key.load == key.load, copy.key.roster == key.roster,
           copy.key.panel == key.panel {
            return copy
        }
        guard let scope = diskScope, let disk else { return nil }
        if missedDocuments.contains(key.panel.id) { return nil }
        guard let restored = disk.loadDocument(scope: scope, key: key) else {
            missedDocuments.insert(key.panel.id)
            return nil
        }
        documents.set(restored, forKey: key.panel.id, cost: restored.html.utf8.count)
        return restored
    }

    func remember(_ document: Document) {
        documents.set(document, forKey: document.key.panel.id, cost: document.html.utf8.count)
        missedDocuments.remove(document.key.panel.id)
        if let scope = diskScope, let disk {
            let record = SpaceDiskCache.DocumentRecord(
                panelID: document.key.panel.id,
                html: document.html,
                documentID: document.id
            )
            disk.saveDocument(scope: scope, panelID: document.key.panel.id, record: record)
        }
    }

    func clearMemory() {
        images.removeAll()
        documents.removeAll()
        missedDocuments.removeAll()
        missedPreviews.removeAll()
    }

    func clear() {
        clearMemory()
    }

    func flushDiskForTesting() {
        disk?.flush()
    }
}

/// Bounded, atomic, non-backed-up disk store in `Library/Caches/SpacePreviews/<scopeHash>/`.
/// Each preview is written as a single atomic file bundling metadata and PNG bytes so pixels
/// and metadata can never tear or mismatch across concurrent readers or crashes.
final class SpaceDiskCache: @unchecked Sendable {
    struct DocumentRecord: Codable, Sendable {
        let panelID: String
        let html: String
        let documentID: UUID
    }

    struct PreviewMeta: Codable, Sendable {
        let panelID: String
        let width: Int
        let scheme: String
        let typeSize: String
        let height: CGFloat
        let clipped: Bool
        let documentID: UUID
        let scale: CGFloat
        let renderedAt: Date
    }

    private struct PreviewBundle: Codable, Sendable {
        let meta: PreviewMeta
        let png: Data
    }

    private let baseURL: URL
    private let ioQueue = DispatchQueue(label: "hermie.space.disk-cache", qos: .utility)
    private let maxBytesPerScope = 20 * 1024 * 1024
    private let maxFilesPerScope = 64

    static func defaultDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "SpacePreviews", directoryHint: .isDirectory)
    }

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    func flush() {
        ioQueue.sync {}
    }

    func clearScope(_ scope: String) {
        let dir = scopeDirectory(scope)
        ioQueue.async {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func hash(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func scopeDirectory(_ scope: String) -> URL {
        baseURL.appending(path: hash("scope:" + scope), directoryHint: .isDirectory)
    }

    private func ensureDirectory(_ dir: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = dir
            try? mutable.setResourceValues(values)
        }
    }

    private func documentURL(scope: String, panelID: String) -> URL {
        scopeDirectory(scope).appending(path: "doc-" + hash(panelID) + ".json")
    }

    private func previewURL(scope: String, diskKey: String) -> URL {
        scopeDirectory(scope).appending(path: "img-" + hash(diskKey) + ".hermiepreview")
    }

    private static func encodePNG(_ cgImage: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    func saveDocument(scope: String, panelID: String, record: DocumentRecord) {
        let dir = scopeDirectory(scope)
        let url = documentURL(scope: scope, panelID: panelID)
        ioQueue.async { [self] in
            ensureDirectory(dir)
            guard let data = try? JSONEncoder().encode(record) else { return }
            try? data.write(to: url, options: [.atomic])
            prune(dir)
        }
    }

    @MainActor
    func loadDocument(scope: String, key: SpacePreviews.Key) -> SpacePreviews.Document? {
        let url = documentURL(scope: scope, panelID: key.panel.id)
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(DocumentRecord.self, from: data),
              record.panelID == key.panel.id else { return nil }
        return SpacePreviews.Document(key: key, html: record.html, id: record.documentID)
    }

    @MainActor
    func savePreview(scope: String, key: SpacePreviews.Key, cgImage: CGImage, meta: PreviewMeta) {
        let dir = scopeDirectory(scope)
        let url = previewURL(scope: scope, diskKey: key.previewDiskKey)
        ioQueue.async { [self] in
            ensureDirectory(dir)
            guard let png = Self.encodePNG(cgImage),
                  let encoded = try? JSONEncoder().encode(PreviewBundle(meta: meta, png: png)) else { return }
            try? encoded.write(to: url, options: [.atomic])
            prune(dir)
        }
    }

    @MainActor
    func loadPreview(scope: String, key: SpacePreviews.Key) -> SpacePreviews.Preview? {
        let url = previewURL(scope: scope, diskKey: key.previewDiskKey)
        guard let data = try? Data(contentsOf: url),
              let bundle = try? JSONDecoder().decode(PreviewBundle.self, from: data),
              bundle.meta.panelID == key.panel.id,
              bundle.meta.width == key.roundedWidth,
              bundle.meta.scheme == key.schemeTag,
              bundle.meta.typeSize == key.typeSizeTag,
              let raw = UIImage(data: bundle.png, scale: max(1, bundle.meta.scale)) else { return nil }
        let age = max(0, Date.now.timeIntervalSince(bundle.meta.renderedAt))
        return SpacePreviews.Preview(
            key: key,
            image: raw,
            height: bundle.meta.height,
            clipped: bundle.meta.clipped,
            documentID: bundle.meta.documentID,
            rendered: ContinuousClock.now - .seconds(age),
            renderedAt: bundle.meta.renderedAt
        )
    }

    private func prune(_ dir: URL) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return }
        var entries: [(url: URL, date: Date, size: Int)] = []
        var total = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: keys)
            let size = values?.fileSize ?? 0
            let date = values?.contentModificationDate ?? .distantPast
            entries.append((url, date, size))
            total += size
        }
        guard entries.count > maxFilesPerScope || total > maxBytesPerScope else { return }
        entries.sort { $0.date < $1.date }
        var remaining = entries.count
        for entry in entries {
            guard remaining > maxFilesPerScope || total > maxBytesPerScope else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
            remaining -= 1
        }
    }
}

extension EnvironmentValues {
    @Entry var spacePreviews: SpacePreviews?
}

@MainActor
final class SpaceCapture {
    weak var view: WKWebView?

    func picture(height: CGFloat) async -> UIImage? {
        guard let view, view.window != nil, view.bounds.width > 0, height > 0 else { return nil }
        let options = WKSnapshotConfiguration()
        options.rect = CGRect(x: 0, y: 0, width: view.bounds.width, height: min(view.bounds.height, height))
        options.afterScreenUpdates = true
        return try? await view.takeSnapshot(configuration: options)
    }
}

struct CreatingSpaceCard: View {
    let roster: RosterModel
    let bot: Bot
    let chat: ChatModel
    let item: ChatModel.SpaceCreation
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var status: String {
        switch item.status {
        case .creating: "Creating…"
        case .waiting: "Waiting for your reply"
        case .review: "Review in chat"
        case .uncertain: "Couldn’t confirm delivery. Check chat."
        case .failed: "Couldn’t create Space"
        }
    }

    @ViewBuilder private var dismissal: some View {
        if item.status != .creating && item.status != .waiting {
            Button("Dismiss", systemImage: "xmark") { chat.dismissCreation(item.id) }
        }
    }

    var body: some View {
        let theme = Theme(scheme)
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: item.subject).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 8) {
                        if item.status == .creating {
                            ProgressView().controlSize(.small)
                        } else if item.status == .waiting {
                            Circle().fill(theme.unread).frame(width: 8, height: 8)
                        }
                        Text(status).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(20).frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
                .background(theme.bubble, in: shape)
                .overlay { shape.strokeBorder(theme.bubbleEdge) }
                HStack(spacing: 5) {
                    BotAvatar(roster.look(for: bot), size: 16)
                    Text(verbatim: bot.title).lineLimit(1)
                }
                .padding(.horizontal, 6).font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the chat")
        .contextMenu {
            Button("Open chat", systemImage: "bubble.left", action: open)
            dismissal
        }
        .accessibilityActions { dismissal }
    }
}

@MainActor struct SpaceMove {
    let index: Int
    let count: Int
    let grid: Bool
    let move: (Int) -> Void

    @ViewBuilder var actions: some View {
        if index > 1 { Button(grid ? "Move to front" : "Move to top", systemImage: "arrow.up.to.line") { move(0) } }
        if index > 0 { Button(grid ? "Move earlier" : "Move up", systemImage: grid ? "arrow.backward" : "arrow.up") { move(index - 1) } }
        if index + 1 < count { Button(grid ? "Move later" : "Move down", systemImage: grid ? "arrow.forward" : "arrow.down") { move(index + 1) } }
    }
}

extension SpacePreviews.Preview {
    var card: some View {
        Image(uiImage: image).resizable().frame(height: height)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    if clipped { LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 44) }
                }
            }
    }
}
