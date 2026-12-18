import HermesBotCore
import HermesBotUI
import HermesKit
import ImageIO
import SwiftUI
import UIKit

/// Files stay scoped to the conversation. Raster images can open larger, PDFs
/// show rendered pages, and other documents keep their existing export path.
struct HandedFile: View {
    let path: String
    @State private var document: Data?
    private var isPDF: Bool {
        !isOwn && !isGone && why == nil && (path as NSString).pathExtension.lowercased() == "pdf"
    }

    let target: ChatTarget
    let roster: RosterModel
    var tile = false
    /// The reply it stands in is finished. Until then the name may be only partly
    /// arrived, and nothing is fetched or saved by it.
    var isSettled = true
    /// The person sent it, in a message of their own.
    var isOwn = false
    /// Why a page this stands for could not be shown, said on the card.
    var why: String?
    /// The gateway said the file is not there: nothing to save.
    var isGone = false
    /// On screen, or near it. A picture far up a long chat is not fetched until it is.
    @State private var isInSight = false
    @State private var picture: UIImage?
    /// It could not be shown as a picture, and is a file like any other from then on.
    @State private var showsCard = false
    @State private var problem: String?
    @State private var isSaving = false
    /// Found gone here, by fetching it to show or to save: there is nothing to save.
    @State private var foundGone = false
    /// The file written where the share sheet can hand it on, while the sheet is up.
    @State private var sharing: SharedFile?
    /// A picture or video being fetched to open, after a tap.
    @State private var opening: Task<Void, Never>?
    /// Where a preview is put up, over the chat.
    @Environment(DetailsAsk.self) private var asks: DetailsAsk?
    @Environment(\.colorScheme) private var scheme

    private var name: String { ReplyFormat.name(of: path) }

    /// Named as a video and found not to be one that can be played.
    @State private var cannotPlay = false

    /// A video, played by a tap on its card.
    private var plays: Bool { FilePreview.isVideo(path) && !isGone && !foundGone && !cannotPlay }

    /// Kinds this app draws itself. Never by what a file says it is, only by its name:
    /// a vector picture can carry a script, and is kept as a file.
    nonisolated static func isPicture(_ path: String) -> Bool {
        ReplyRun.isPicture(path)
    }

    var body: some View {
        let theme = Theme(scheme)
        Group {
            if let document, isPDF {
                VStack(alignment: .leading) {
                    ReplyPDF(name: name, theme: theme, data: document, saving: isSaving, save: save)
                        .measureReply(.pdf)
                    if let problem { Text(problem).font(.footnote).foregroundStyle(theme.secondaryText) }
                }
            } else if isPDF && !showsCard {
                ProgressView().frame(maxWidth: .infinity, minHeight: 96)
            } else if Self.isPicture(path), !showsCard {
                if let picture {
                    VStack(alignment: isOwn ? .trailing : .leading, spacing: 4) {
                        ReplyImageButton(action: open) {
                            ReplyPicture(image: Image(uiImage: picture), path: path, tile: tile, theme: theme,
                                         width: isOwn ? min(picture.size.width, 240) : 420, height: isOwn ? 300 : 380)
                                .opacity(opening == nil && !isSaving ? 1 : 0.6)
                        }
                        .buttonStyle(PressDims())
                        .measureReply(tile || isOwn ? nil : .image)
                        .disabled(!isSettled || opening != nil || isSaving)
                        .accessibilityLabel("Picture, \(name)")
                        .accessibilityHint("Shows full screen")
                        // Why it could not be opened.
                        if let problem {
                            Text(problem)
                                .font(.system(size: 13))
                                .foregroundStyle(theme.secondaryText)
                                .frame(maxWidth: 300, alignment: isOwn ? .trailing : .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(theme.codeBlock)
                        .frame(width: tile ? nil : 220, height: tile ? nil : 150)
                        .overlay(ProgressView())
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
                        .accessibilityLabel("Loading picture, \(name)")
                }
            } else if tile {
                Button { save() } label: {
                    Image(systemName: "photo.badge.exclamationmark").frame(maxWidth: .infinity, maxHeight: .infinity)
                }.buttonStyle(.plain).disabled(foundGone || isGone || isSaving || !isSettled)
                    .accessibilityLabel("Image unavailable, save \(name)")
            } else {
                card(theme)
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { isInSight = $0 }
        // Fetched once the reply is finished and the picture is in sight, and once only.
        .task(id: isSettled && isInSight) {
            guard isSettled, isInSight, Self.isPicture(path) || isPDF, picture == nil, document == nil, !showsCard else { return }
            do {
                let file = try await roster.file(at: path, from: target, limit: PickedFile.pictureLimit)
                guard !Task.isCancelled else { return }
                if isPDF { document = file.data; return }
                // Read off the main thread: decoding is the costly part.
                let image = await PictureMaker.shared.picture(from: file.data)
                guard !Task.isCancelled else { return }
                if let image {
                    picture = image
                } else {
                    problem = "This isn't a picture that can be shown here. Save it to look at it."
                    showsCard = true
                }
            } catch is CancellationError {
            } catch {
                problem = Self.text(for: error)
                foundGone = Self.isGone(error)
                showsCard = true
            }
        }
        .sheet(item: $sharing) { shared in
            ShareSheet(url: shared.url)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
                .onDisappear { FilePreview.letGo(shared.url) }
        }
        .onDisappear { opening?.cancel() }
    }

    private func card(_ theme: Theme) -> some View {
        HStack(spacing: 0) {
            if plays {
                // The whole of the card but its Save, edge to edge.
                Button(action: open) {
                    cardLabel(theme)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressDims())
                .disabled(!isSettled || opening != nil || isSaving)
                .accessibilityLabel("Video, \(name)")
                .accessibilityValue(opening != nil ? "Opening" : problem ?? "")
                .accessibilityHint("Plays full screen")
            } else {
                cardLabel(theme)
            }
            if !foundGone, !isGone {
                Button(action: save) {
                    Text(isSaving ? "Saving…" : "Save")
                        .font(.system(size: 15))
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(theme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                }
                .buttonStyle(PressDims())
                .disabled(isSaving || !isSettled || opening != nil)
                .padding(.trailing, 10)
            }
        }
        .frame(maxWidth: 320, alignment: .leading)
        .background(theme.codeBlock, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
        .accessibilityElement(children: plays ? .contain : .combine)
    }

    private func cardLabel(_ theme: Theme) -> some View {
        HStack(spacing: 10) {
            FileTile(symbol: "doc", plays: plays)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(opening != nil ? "Opening…" : problem ?? why ?? (isOwn ? "You sent this" : "\(plays ? "Video" : "File") from \(target.speakerTitle)"))
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
        .padding(.trailing, 18)
        .padding(.vertical, 9)
    }

    /// Fetches a picture or a video and opens it full screen in Quick Look, once its bytes
    /// say it is what its name says (`FilePreview`). A picture is the one already drawn,
    /// kept by the roster; a video is fetched only now, at most as large as any file.
    private func open() {
        guard opening == nil, isSettled, let kind = FilePreview.kind(of: path) else { return }
        problem = nil
        opening = Task {
            defer { opening = nil }
            do {
                let file = try await roster.file(at: path, from: target, limit: kind == .picture ? PickedFile.pictureLimit : 30_000_000)
                try Task.checkCancellation()
                let place = try await FilePreview.ready(file.data, named: name, as: kind)
                // One preview at a time: a file that came after another was opened waits for
                // another tap.
                guard !Task.isCancelled, let asks, asks.previewing == nil else { return FilePreview.letGo(place) }
                asks.previewing = place
            } catch is CancellationError {
            } catch is FilePreview.Refused {
                // A picture already drawn is one; should Quick Look's check still differ, it
                // is offered to keep, as before.
                if kind == .picture { return save() }
                problem = "This isn't a video that can be played here. Save it to watch it."
                cannotPlay = true
            } catch let error as CocoaError {
                problem = "Couldn't open it: \(error.localizedDescription)"
            } catch {
                problem = Self.text(for: error)
                foundGone = Self.isGone(error)
            }
        }
    }

    /// Fetches the whole file and hands it to the share sheet under a plain name, where
    /// Save to Files, Photos and the rest are. It is never opened from here.
    private func save() {
        guard !isSaving, isSettled else { return }
        isSaving = true
        problem = nil
        Task {
            defer { isSaving = false }
            do {
                let bytes: Data
                if let document { bytes = document }
                else { bytes = try await roster.file(at: path, from: target).data }
                let place = try await FilePreview.written(bytes, named: Self.plainName(name))
                sharing = SharedFile(url: place)
            } catch is CancellationError {
            } catch let error as CocoaError {
                problem = "Couldn't save it: \(error.localizedDescription)"
            } catch {
                problem = Self.text(for: error)
                foundGone = Self.isGone(error)
            }
        }
    }

    /// Only ever a plain name, whatever the bot called the file: nothing that climbs out
    /// of its folder or hides in it, and no marks that make one name look like another.
    nonisolated static func plainName(_ name: String) -> String {
        var safe = String(String.UnicodeScalarView(name.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && !(0x202A...0x202E).contains(scalar.value) && !(0x2066...0x2069).contains(scalar.value)
                && scalar.value != 0x200E && scalar.value != 0x200F
        }))
        safe = safe.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_").trimmingCharacters(in: .whitespaces)
        while let first = safe.first, first == "." || first == " " { safe.removeFirst() }
        while safe.utf8.count > 200 {
            let kind = (safe as NSString).pathExtension, base = (safe as NSString).deletingPathExtension
            safe = kind.isEmpty || kind.utf8.count > 20 ? String(safe.dropLast()) : String(base.dropLast()) + "." + kind
        }
        return safe.isEmpty ? "File" : safe
    }

    static func isGone(_ error: any Error) -> Bool {
        if case GatewayError.rejected(code: 404, _) = error { return true }
        return false
    }

    static func text(for error: any Error) -> String {
        switch error {
        case GatewayError.unauthorized: "The gateway didn't let the app in. Open Settings to see why."
        case GatewayError.rejected(_, let message) where !message.isEmpty: message
        default: "Couldn't get this file from the gateway."
        }
    }
}

/// A file written for the share sheet.
struct SharedFile: Identifiable {
    let url: URL
    var id: URL { url }
}

/// The system's share sheet for one file.
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Makes pictures one at a time, off the main thread: unpacking even one large picture
/// takes a good deal of memory for a moment, and a chat may hold many.
actor PictureMaker {
    static let shared = PictureMaker()

    /// A picture made from what the gateway sent, drawn no larger than a chat needs. What it
    /// is is read from the bytes, not the name, and it is turned away before any of it is
    /// unpacked if it is not a plain picture or is of a size no chat needs: a small file can
    /// claim to be a picture of enormous size, to use up memory.
    func picture(from data: Data, noLargerThan most: Int = 1400) -> UIImage? {
        guard let source = Self.plainPicture(data) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: most, kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // In points for a screen of triple density, so it is drawn at about its own size.
        return UIImage(cgImage: small, scale: 3, orientation: .up)
    }

    /// The bytes are a plain picture of a sane size, read without unpacking it.
    nonisolated static func isPlainPicture(_ data: Data) -> Bool { plainPicture(data) != nil }

    private nonisolated static func plainPicture(_ data: Data) -> CGImageSource? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let kind = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp", "public.webp", "public.heic", "public.heif", "com.microsoft.bmp", "public.tiff"].contains(kind),
              let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = about[kCGImagePropertyPixelWidth] as? Int, let height = about[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20_000, height <= 20_000, width * height <= 80_000_000
        else { return nil }
        return source
    }
}

/// One picked file above the message box, with a way to take it out again.
struct PickedChip: View {
    let file: PickedFile
    let remove: () -> Void
    @State private var picture: UIImage?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Group {
            if file.isPicture {
                // A picture as the reference has it: a thumbnail with its close button on the corner.
                Group {
                    if let picture {
                        Image(uiImage: picture).resizable().scaledToFill()
                    } else {
                        theme.codeBlock
                    }
                }
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "doc")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    Text(verbatim: file.name)
                        .font(.system(size: 14))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 140, alignment: .leading)
                }
                .padding(.leading, 6)
                .padding(.trailing, 26)
                .frame(height: 48)
                // A wash on the glass box it sits in, not a patch over it.
                .background(.quinary, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(theme.text)
                    .frame(width: 20, height: 20)
                    .background(theme.raised, in: Circle())
                    .overlay(Circle().strokeBorder(theme.hairline))
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -4)
            .accessibilityLabel("Remove \(file.name)")
        }
        .task {
            guard file.isPicture else { return }
            picture = await PictureMaker.shared.picture(from: file.data, noLargerThan: 240)
        }
    }
}

/// What went with a message the person sent, above its words: pictures as pictures, other
/// files by name. For a message on its way these are the files as picked; for a stored
/// one, what the gateway holds.
struct SentAttachments: View {
    let picked: [PickedFile]
    let images: [String]
    let files: [String]
    let target: ChatTarget
    let roster: RosterModel
    /// The colour of the person's bubble, which a file's name sits on.
    let color: AvatarColor
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(picked.filter(\.isPicture)) { PickedPicture(file: $0) }
            ForEach(images, id: \.self) { path in
                HandedFile(path: path, target: target, roster: roster, isOwn: true)
                    .id(path)
            }
            ForEach(Array((picked.filter { !$0.isPicture }.map(\.name) + files).enumerated()), id: \.offset) { _, name in
                Label { Text(verbatim: name).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "doc") }
                    .font(.system(size: 15))
                    .foregroundStyle(color.words(scheme))
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                    .frame(maxWidth: 260, alignment: .leading)
                    .fixedSize()
                    .background(color.fill(scheme).opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel("Attached file, \(name)")
            }
        }
    }
}

/// A picture as picked, shown from what was read while it is on its way.
private struct PickedPicture: View {
    let file: PickedFile
    @State private var picture: UIImage?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Group {
            if let picture {
                Image(uiImage: picture)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: min(picture.size.width, 240), maxHeight: 300)
            } else {
                theme.codeBlock.frame(width: 160, height: 110)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
        .task { picture = await PictureMaker.shared.picture(from: file.data, noLargerThan: 800) }
        .accessibilityLabel("Picture, \(file.name)")
    }
}

/// The camera, for a photo to send.
struct CameraPicker: UIViewControllerRepresentable {
    let taken: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.taken(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
