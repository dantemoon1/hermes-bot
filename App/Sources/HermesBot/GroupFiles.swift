import AppKit
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// A file that came with something said in a group chat: a picture shown where it stands,
/// anything else a card with its name and a way to keep it, as a file a bot hands over in
/// its own chat is (`HandedFile`). It is read from the gateway by the group's own call, and
/// nothing of it is ever opened or run.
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
    @State private var picture: NSImage?
    @State private var showsCard = false
    @State private var problem: String?
    @State private var isSaving = false
    @State private var saved = false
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
        case .said(let file, _): file.isPicture && HandedFile.isPicture(file.name) && (file.size ?? 0) <= HandedFile.pictureLimit
        case .picked(let file): file.isPicture
        }
    }

    private var canFetch: Bool { roster.groupState.support?.givesFiles ?? false }

    var body: some View {
        let theme = Theme(scheme)
        Group {
            if isPicture, !showsCard {
                if let picture {
                    Image(nsImage: picture)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: min(picture.size.width, 420), maxHeight: 420, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
                        .contextMenu { if case .said = source { Button("Save Picture…") { save() } } }
                        .accessibilityLabel("Picture, \(name)")
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(theme.codeBlock)
                        .frame(width: 220, height: 140)
                        .overlay(ProgressView().controlSize(.small))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
                        .accessibilityLabel("Loading picture, \(name)")
                }
            } else {
                card(theme)
            }
        }
        .padding(.vertical, 2)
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
    }

    private var note: String {
        if let problem { return problem }
        if saved { return "Saved to Downloads" }
        if case .said(let file, _) = source, let size = file.size {
            let weight = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            return isOwn ? "You sent this · \(weight)" : from.isEmpty ? weight : "From \(from) · \(weight)"
        }
        return isOwn ? "You sent this" : "File"
    }

    private func card(_ theme: Theme) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isPicture ? "photo" : "doc")
                .font(.system(size: 15))
                .foregroundStyle(theme.secondaryText)
                .frame(width: 32, height: 32)
                .background(theme.raised, in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(note)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(2)
            }
            if case .said = source, canFetch {
                Spacer(minLength: 8)
                WhenHovered { isHovered in
                    Button(action: save) {
                        Text(isSaving ? "Saving…" : "Save")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.text)
                            .padding(.horizontal, 11)
                            .frame(height: 26)
                            .background(isHovered ? theme.raisedHover : theme.raised, in: Capsule())
                            .overlay(Capsule().strokeBorder(theme.hairline))
                    }
                }
                .buttonStyle(.plain)
                .disabled(isSaving)
                .help("Save to Downloads")
            }
        }
        .lineSpacing(0)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: 320, alignment: .leading)
        .frame(minHeight: 50)
        .background(theme.codeBlock, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
        .accessibilityElement(children: .combine)
    }

    /// Saves it to Downloads as any file from a bot is saved: under a plain name, replacing
    /// nothing, and marked so that macOS asks before it is first opened.
    private func save() {
        guard case .said(let file, let event) = source, !isSaving else { return }
        isSaving = true
        problem = nil
        Task {
            defer { isSaving = false }
            do {
                let data = try await roster.groupFile(file, of: event, in: group)
                let name = file.name
                let place = try await Task.detached { try HandedFile.write(data, named: name) }.value
                saved = true
                NSWorkspace.shared.activateFileViewerSelecting([place])
            } catch is CancellationError {
            } catch let error as CocoaError {
                problem = "Couldn't save it: \(error.localizedDescription)"
            } catch {
                problem = HandedFile.text(for: error)
            }
        }
    }
}

/// Watches for a paste of files or a picture into a group's message box, which the box
/// itself would take as nothing: Command and V alone, in the main window with no sheet,
/// with the caret in a text field.
@MainActor
final class GroupPaste {
    private var monitor: Any?
    var isOn = false
    var take: (() -> Bool)?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isOn,
                  event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                  Self.isV(event),
                  let window = event.window, window.isKeyWindow, window.canBecomeMain, window.attachedSheet == nil,
                  window.firstResponder is NSTextView
            else { return event }
            return self.take?() == true ? nil : event
        }
    }

    /// The key that pastes: whichever types "v" as the keyboard is set, or the key in V's
    /// place where it is set to letters that are not these, as in a bot's chat.
    private static func isV(_ event: NSEvent) -> Bool {
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if typed == "v" { return true }
        return event.keyCode == 9 && !typed.isEmpty && !typed.unicodeScalars.allSatisfy(\.isASCII)
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        // What it would call holds the view's state, which holds this.
        take = nil
        isOn = false
    }
}
