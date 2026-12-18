import HermesBotUI
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The round plus beside a message box: a menu of where to attach from, in the reference's
/// words (`047`), for a bot's chat and a group's alike. What is picked is handed on as files
/// to read; their places are held from the moment they are chosen, so Send waits for them.
struct AttachPlus: View {
    let canAttach: Bool
    /// Most pictures Photos lets be picked at once.
    var mostPictures = 10
    /// Holds places for files on their way, and says how many were held.
    let expect: (Int) -> Int
    /// Files to read in, with the places held for them, and how many photos could not be had.
    let attach: ([URL], Int, Int) -> Void
    let attachPicture: (Data) -> Void
    @State private var pickingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var pickingFiles = false
    @State private var takingPhoto = false
    /// A picture is on the pasteboard to attach: asked again when the pasteboard changes or the
    /// app comes back to the front, since the menu is built before it is opened.
    @State private var canPaste = UIPasteboard.general.hasImages
    @Environment(DetailsAsk.self) private var asks
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme

    /// Photos, the camera or Files is up, over the chat.
    private var isOver: Bool { pickingPhotos || pickingFiles || takingPhoto }

    var body: some View {
        let theme = Theme(scheme)
        Menu {
            Button("Attach Image", systemImage: "photo.on.rectangle") { pickingPhotos = true }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Take Photo", systemImage: "camera") { takingPhoto = true }
            }
            Button("Choose File", systemImage: "folder") { pickingFiles = true }
            if canPaste {
                Button("Paste Image", systemImage: "doc.on.clipboard") {
                    if let png = UIPasteboard.general.image?.pngData() { attachPicture(png) }
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 19, weight: .regular))
                // Not on offer while the bot is answering, and seen not to be: the glyph fades,
                // and the round stays whole over the chat.
                .foregroundStyle(Color.primary.opacity(canAttach ? 1 : 0.35))
                .frame(width: 48, height: 48)
                .floating(in: Circle(), theme: theme, glass: true, interactive: canAttach)
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .disabled(!canAttach)
        .accessibilityLabel("Attach")
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: mostPictures, matching: .images)
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            takePhotos(items)
        }
        // Files, not folders: a folder cannot go with a message.
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            // Copied away from the screen, a large file taking its time; Send waits for them.
            let held = expect(urls.count)
            Task {
                let copies = await Task.detached { urls.compactMap { Self.copied($0) } }.value
                attach(copies, held, 0)
            }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { image in
                let url = image.jpegData(compressionQuality: 0.9).flatMap { Self.written($0, named: "Photo.jpg") }
                attach(url.map { [$0] } ?? [], 0, url == nil ? 1 : 0)
            }
            .ignoresSafeArea()
        }
        // Nothing under it is being looked at.
        .onChange(of: isOver) { asks.isAttaching = isOver }
        .onDisappear { asks.isAttaching = false }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in canPaste = UIPasteboard.general.hasImages }
        .onChange(of: phase) { _, now in if now == .active { canPaste = UIPasteboard.general.hasImages } }
    }

    /// Photos chosen in the library: each written where it can be read as a file, in the
    /// kind it was taken in (a photo in HEIC is made a JPEG as it is read). One that cannot be
    /// had (in iCloud, with no connection) is left out, and said.
    private func takePhotos(_ items: [PhotosPickerItem]) {
        // Their places are held from now: Send waits until they are in the box.
        let held = expect(items.count)
        Task {
            var urls: [URL] = []
            for (index, item) in items.enumerated() {
                guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
                let ending = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let name = items.count > 1 ? "Photo \(index + 1).\(ending)" : "Photo.\(ending)"
                if let url = Self.written(data, named: name) { urls.append(url) }
            }
            attach(urls, held, items.count - urls.count)
        }
    }

    /// A file chosen in Files, copied while the app may read it, since it is read later.
    nonisolated private static func copied(_ url: URL) -> URL? {
        let reachable = url.startAccessingSecurityScopedResource()
        defer { if reachable { url.stopAccessingSecurityScopedResource() } }
        guard let folder = folder() else { return nil }
        let place = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: url, to: place)
            return place
        } catch {
            // Said as a file that could not be read, by its own name.
            return url
        }
    }

    private static func written(_ data: Data, named name: String) -> URL? {
        guard let folder = folder() else { return nil }
        let place = folder.appendingPathComponent(name)
        return (try? data.write(to: place)) == nil ? nil : place
    }

    /// A folder of its own for each file, so two of one name do not meet. In the app's
    /// temporary folder, which the system empties.
    nonisolated private static func folder() -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("picked-\(UUID().uuidString)", isDirectory: true)
        return (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) == nil ? nil : folder
    }
}
