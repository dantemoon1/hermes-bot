import AVFoundation
import Foundation
import HermesBotUI
import ImageIO
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A picture or a video a bot handed over, opened full screen in the system's Quick Look over
/// the chat: pinch to zoom, play a video, close with its X, and its own title menu and share
/// button for Save to Photos, Save to Files and the rest.
///
/// What Quick Look is given is only ever a copy written for it under a plain name, of a kind
/// this app names and whose bytes say it is that kind: a plain picture (the kinds
/// `PictureMaker` draws, of a size it would draw), or a self-contained MP4 or QuickTime
/// movie with a video track that AVFoundation can play. Never a page, a document, a model or
/// anything else Quick Look could open, whatever the file is called.
enum FilePreview {
    enum Kind: Equatable {
        case picture, video
    }

    /// The video kinds a tap plays, by name. A file is played only if its bytes agree.
    nonisolated static let videoEndings: Set<String> = ["mp4", "m4v", "mov"]

    /// What a file may be opened as, by its name alone.
    nonisolated static func kind(of name: String) -> Kind? {
        if HandedFile.isPicture(name) { return .picture }
        return isVideo(name) ? .video : nil
    }

    nonisolated static func isVideo(_ name: String) -> Bool {
        videoEndings.contains((name as NSString).pathExtension.lowercased())
    }

    /// The bytes are what the name says, as far as can be told without unpacking them: a
    /// picture `PictureMaker` would draw, or an ISO media or QuickTime file.
    nonisolated static func holds(_ kind: Kind, _ data: Data) -> Bool {
        switch kind {
        case .picture: PictureMaker.isPlainPicture(data)
        case .video: looksLikeMovie(data)
        }
    }

    /// An MP4 (and M4V and most QuickTime files) opens with its `ftyp` box; an older
    /// QuickTime movie with one of its own top-level atoms.
    nonisolated static func looksLikeMovie(_ data: Data) -> Bool {
        guard data.count >= 16 else { return false }
        let start = data.startIndex
        let atom = String(decoding: data[(start + 4)..<(start + 8)], as: UTF8.self)
        return ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"].contains(atom)
    }

    enum Refused: Error {
        /// The bytes are not the kind the name says, or not one this app opens.
        case notThatKind
    }

    /// Writes the file where Quick Look can read it, once its bytes say it is the kind its
    /// name says; a video also only once AVFoundation finds it playable with a video track
    /// and nothing it would reach outside the file itself. Off the main thread.
    nonisolated static func ready(_ data: Data, named name: String, as kind: Kind) async throws -> URL {
        guard holds(kind, data) else { throw Refused.notThatKind }
        let place = try await written(data, named: named(HandedFile.plainName(name), as: kind, data))
        if kind == .video {
            // A movie can name media in other files; one that needs any is not played.
            let asset = AVURLAsset(url: place, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
            let playable = (try? await asset.load(.isPlayable)) ?? false
            let pictures = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            guard playable, !pictures.isEmpty else {
                letGo(place)
                // A look cut short says nothing of the file.
                try Task.checkCancellation()
                throw Refused.notThatKind
            }
        }
        return place
    }

    /// A picture's copy ends as the kind its bytes are, which Quick Look goes by: a `.png`
    /// that holds a JPEG is written as `.jpeg`.
    nonisolated static func named(_ name: String, as kind: Kind, _ data: Data) -> String {
        guard kind == .picture,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }),
              let ending = type.preferredFilenameExtension,
              UTType(filenameExtension: (name as NSString).pathExtension) != type
        else { return name }
        return ((name as NSString).deletingPathExtension as NSString).appendingPathExtension(ending) ?? name
    }

    /// The file written under a plain name in a folder of its own, where a share sheet or a
    /// preview can read it. Never over anything.
    nonisolated static func written(_ data: Data, named name: String) async throws -> URL {
        // Off the main thread: it may be tens of megabytes.
        try await Task.detached {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("handed-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let place = folder.appendingPathComponent(name)
            try data.write(to: place, options: .withoutOverwriting)
            return place
        }.value
    }

    /// Takes away, off the main thread, every copy `written` left: at launch, when none is
    /// in use, those left by a run that ended with one up.
    nonisolated static func sweep() {
        // Only those made before now, so a copy for a preview opened meanwhile stays.
        let launched = Date.now
        Task.detached(priority: .background) {
            let temporary = FileManager.default.temporaryDirectory
            for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? [] where name.hasPrefix("handed-") {
                let folder = temporary.appendingPathComponent(name, isDirectory: true)
                guard let made = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate, made < launched else { continue }
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    /// Takes away a copy written by `written`, folder and all.
    nonisolated static func letGo(_ place: URL) {
        let folder = place.deletingLastPathComponent()
        guard folder.lastPathComponent.hasPrefix("handed-") else { return }
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Puts up Quick Look for `previewing` from the window's front view controller, over either
/// layout and the pane, and says when it has gone. UIKit's own presentation rather than
/// SwiftUI's `quickLookPreview`, so Markup is not offered: it would mark up a copy that is let
/// go when the preview closes.
struct FilePreviewPresenter: UIViewControllerRepresentable {
    @Binding var previewing: URL?

    func makeUIViewController(context: Context) -> UIViewController {
        let host = UIViewController()
        host.view.isUserInteractionEnabled = false
        return host
    }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.host = host
        coordinator.closed = { previewing = nil }
        coordinator.wanted = previewing
        guard coordinator.shown?.url != previewing else { return }
        // One at a time: a preview going away is let go before the next is put up, since
        // UIKit refuses to present while it dismisses.
        coordinator.close { [weak coordinator] in coordinator?.putUp() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Taken away with what it covers: the preview goes too.
    static func dismantleUIViewController(_ host: UIViewController, coordinator: Coordinator) {
        coordinator.wanted = nil
        coordinator.close {}
        coordinator.closed()
    }

    @MainActor final class Coordinator: NSObject, QLPreviewControllerDataSource, @preconcurrency QLPreviewControllerDelegate {
        weak var host: UIViewController?
        var wanted: URL?
        var shown: (url: URL, controller: QLPreviewController)?
        var closed: () -> Void = {}

        /// Whether a preview is going away, and what to do once it has: UIKit will not put up
        /// another until then.
        private var dismissing = false
        private var afterDismissing: (() -> Void)?

        /// Puts away a preview still up, as when it was asked for no longer, and then does
        /// `next`, once any preview going away has gone.
        func close(then next: @escaping () -> Void) {
            if dismissing { return afterDismissing = next }
            guard let (_, controller) = shown else { return next() }
            shown = nil
            guard controller.presentingViewController != nil, !controller.isBeingDismissed else { return next() }
            dismissing = true
            afterDismissing = next
            controller.dismiss(animated: true) { [weak self] in
                guard let self else { return }
                dismissing = false
                let then = afterDismissing
                afterDismissing = nil
                then?()
            }
        }

        /// Puts up what is wanted, if it still is and nothing is up. UIKit refuses to present
        /// during another presentation's coming or going, so it waits for that to end; with no
        /// window to present from it says the preview has gone, so the chat is not left covered
        /// by a preview nobody sees. (Quick Look's own controller cannot be asked afterwards
        /// whether it came: it does not say, whether it did or not.)
        func putUp() {
            guard let url = wanted, shown == nil, !dismissing else { return }
            // From whatever is in front, so it goes over a sheet as well as the stack.
            var front = host?.view.window?.rootViewController
            while let next = front?.presentedViewController, !next.isBeingDismissed { front = next }
            guard let front else {
                Task { @MainActor [weak self] in
                    guard let self, wanted == url, shown == nil else { return }
                    closed()
                }
                return
            }
            if let moving = front.transitionCoordinator ?? front.presentedViewController?.transitionCoordinator {
                // Tried again off UIKit's callback, where the finished transition is still about.
                moving.animate(alongsideTransition: nil) { [weak self] _ in
                    DispatchQueue.main.async { self?.putUp() }
                }
                return
            }
            // The keyboard stands in a window of its own and would cover the preview.
            UIResponder.beingTypedIn?.resignFirstResponder()
            let preview = QLPreviewController()
            preview.dataSource = self
            preview.delegate = self
            // Over the whole screen, so the only ways out are Quick Look's own, which say so;
            // over it rather than in its place, so what is under it is not taken out of the
            // window, which SwiftUI would take for the chat going away.
            preview.modalPresentationStyle = .overFullScreen
            shown = (url, preview)
            front.present(preview, animated: true)
            // Should UIKit have refused it after all, the preview is never in a window: it is
            // said to have gone, so the chat is not left covered by a preview nobody sees.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak preview] in
                guard let self, let preview, shown?.controller === preview,
                      preview.presentingViewController == nil, !preview.isViewLoaded || preview.view.window == nil, wanted == url
                else { return }
                shown = nil
                closed()
            }
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { shown?.controller === controller ? 1 : 0 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            (shown?.url ?? URL(fileURLWithPath: "/dev/null")) as NSURL
        }

        func previewController(_ controller: QLPreviewController, editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode { .disabled }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            guard shown?.controller === controller else { return }
            shown = nil
            closed()
        }
    }
}

/// The square at the head of a file's card: what kind of file it is, or, for a video that a
/// tap plays, a play mark in the words' colour with the Save pill's edge, so it reads as
/// something to press.
struct FileTile: View {
    let symbol: String
    var plays = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Image(systemName: plays ? "play.fill" : symbol)
            .font(.system(size: plays ? 15 : 17))
            .foregroundStyle(plays ? theme.text : theme.secondaryText)
            .frame(width: 36, height: 36)
            .background(theme.raised, in: RoundedRectangle(cornerRadius: 8))
            .overlay { if plays { RoundedRectangle(cornerRadius: 8).strokeBorder(theme.hairline) } }
    }
}

/// A card or picture that opens something: dimmed while pressed.
struct PressDims: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}
