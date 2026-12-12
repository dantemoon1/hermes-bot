import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit

/// A file that came with something said in a group chat: a picture shown where it stands,
/// anything else a card with its name and a way to keep it, as a file a bot hands over in its
/// own chat is (`HandedFile`). It is read from the gateway by the group's own call, and
/// nothing of it is ever run: a picture is drawn, a tap on a picture or a video's card opens
/// it in Quick Look once its bytes say it is one (`FilePreview`), and any other file is only
/// handed to the share sheet.
struct GroupFileView: View {
    enum Source: Equatable {
        /// In the group's log: the gateway's file, and the message it came with.
        case said(GroupFile, event: String)
        /// Picked here and still on its way with a message.
        case picked(PickedFile)
    }

    let source: Source
    let group: GroupChat
    let roster: RosterModel
    /// The person sent it.
    var isOwn = false
    /// Who handed it over, for the card's second line.
    var from = ""

    @State private var isInSight = false
    @State private var picture: UIImage?
    @State private var showsCard = false
    @State private var problem: String?
    @State private var isSaving = false
    @State private var sharing: SharedFile?
    /// A picture or video being fetched to open, after a tap.
    @State private var opening: Task<Void, Never>?
    /// Named as a video and found not to be one that can be played.
    @State private var cannotPlay = false
    /// Where a preview is put up, over the chat.
    @Environment(DetailsAsk.self) private var asks: DetailsAsk?
    @Environment(\.colorScheme) private var scheme

    private var name: String {
        switch source {
        case .said(let file, _): ShownText.visible(file.name, oneLine: true)
        case .picked(let file): file.name
        }
    }

    /// Drawn as a picture only when the gateway says it is one, its name ends as one, and it
    /// is no larger than this app shows; what it is is then read from its bytes.
    private var isPicture: Bool {
        switch source {
        case .said(let file, _): file.isPicture && HandedFile.isPicture(file.name) && (file.size ?? 0) <= PickedFile.pictureLimit
        case .picked(let file): file.isPicture
        }
    }

    private var canFetch: Bool { roster.groupState.support?.givesFiles ?? false }

    /// A video in the group's log, played by a tap on its card.
    private var plays: Bool {
        guard case .said(let file, _) = source else { return false }
        return !file.isPicture && FilePreview.isVideo(file.name) && canFetch && !cannotPlay
    }

    var body: some View {
        let theme = Theme(scheme)
        Group {
            if isPicture, !showsCard {
                if let picture {
                    VStack(alignment: isOwn ? .trailing : .leading, spacing: 4) {
                        Button(action: open) {
                            Image(uiImage: picture)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: min(picture.size.width, isOwn ? 240 : 300), maxHeight: isOwn ? 300 : 360, alignment: .leading)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
                                .opacity(isSaving || opening != nil ? 0.6 : 1)
                        }
                        .buttonStyle(PressDims())
                        .disabled(!isSaid || !canFetch || isSaving || opening != nil)
                        .accessibilityLabel("Picture, \(name)")
                        .accessibilityHint("Shows full screen")
                        // Why a save of it did not go.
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
                        .frame(width: 220, height: 150)
                        .overlay(ProgressView())
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
                        .accessibilityLabel("Loading picture, \(name)")
                }
            } else {
                card(theme)
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { isInSight = $0 }
        // Fetched once it is in sight, and once only.
        .task(id: isInSight) {
            guard isInSight, isPicture, picture == nil, !showsCard else { return }
            do {
                let data: Data
                switch source {
                case .picked(let file): data = file.data
                case .said(let file, let event):
                    guard canFetch else {
                        showsCard = true
                        return
                    }
                    data = try await roster.groupFile(file, of: event, in: group)
                }
                guard !Task.isCancelled else { return }
                if let image = await PictureMaker.shared.picture(from: data) {
                    picture = image
                } else {
                    problem = "This isn't a picture that can be shown here. Save it to look at it."
                    showsCard = true
                }
            } catch is CancellationError {
            } catch {
                problem = HandedFile.text(for: error)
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

    private var isSaid: Bool { if case .said = source { true } else { false } }

    private var note: String {
        if opening != nil { return "Opening…" }
        if let problem { return problem }
        if case .said(let file, _) = source, let size = file.size {
            let weight = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            return isOwn ? "You sent this · \(weight)" : from.isEmpty ? weight : "From \(from) · \(weight)"
        }
        if isOwn { return "You sent this" }
        let kind = plays ? "Video" : "File"
        return from.isEmpty ? kind : "\(kind) from \(from)"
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
                .disabled(opening != nil || isSaving)
                .accessibilityLabel("Video, \(name)")
                .accessibilityValue(opening != nil ? "Opening" : problem ?? "")
                .accessibilityHint("Plays full screen")
            } else {
                cardLabel(theme)
            }
            if isSaid, canFetch {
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
                .disabled(isSaving || opening != nil)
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
            FileTile(symbol: isPicture ? "photo" : "doc", plays: plays)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(note)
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

    /// Fetches a picture or a video of the group's log and opens it full screen in Quick
    /// Look, once its bytes say it is what its name says (`FilePreview`).
    private func open() {
        guard case .said(let file, let event) = source, opening == nil, canFetch else { return }
        let kind: FilePreview.Kind
        if isPicture { kind = .picture } else if plays { kind = .video } else { return }
        problem = nil
        opening = Task {
            defer { opening = nil }
            do {
                let data = try await roster.groupFile(file, of: event, in: group)
                try Task.checkCancellation()
                let place = try await FilePreview.ready(data, named: file.name, as: kind)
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
                problem = HandedFile.text(for: error)
            }
        }
    }
    /// Fetches the whole file and hands it to the share sheet under a plain name, where
    /// Save to Files, Photos and the rest are. It is never opened from here.
    private func save() {
        guard case .said(let file, let event) = source, !isSaving, canFetch else { return }
        isSaving = true
        problem = nil
        Task {
            defer { isSaving = false }
            do {
                let data = try await roster.groupFile(file, of: event, in: group)
                let place = try await FilePreview.written(data, named: HandedFile.plainName(file.name))
                sharing = SharedFile(url: place)
            } catch is CancellationError {
            } catch let error as CocoaError {
                problem = "Couldn't save it: \(error.localizedDescription)"
            } catch {
                problem = HandedFile.text(for: error)
            }
        }
    }
}
