import AppKit
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// One picked file in the message box, with a way to take it out again.
struct PickedChip: View {
    let file: PickedFile
    let remove: () -> Void
    @State private var picture: NSImage?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 8) {
            Group {
                if let picture {
                    Image(nsImage: picture).resizable().scaledToFill()
                } else {
                    Image(systemName: file.isPicture ? "photo" : "doc")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                }
            }
            .frame(width: 30, height: 30)
            .background(theme.raised)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            Text(file.name)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 150, alignment: .leading)
            WhenHovered { isHovered in
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                        .frame(width: 18, height: 18)
                        .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(file.name)")
        }
        .padding(.leading, 5)
        .padding(.trailing, 6)
        .frame(height: 40)
        .background(theme.codeBlock, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
        .task {
            guard file.isPicture else { return }
            picture = await PictureMaker.shared.picture(from: file.data, noLargerThan: 96)
        }
        .accessibilityElement(children: .contain)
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
            ForEach(picked.filter(\.isPicture)) { file in
                PickedPicture(file: file)
            }
            ForEach(images, id: \.self) { path in
                HandedFile(path: path, target: target, roster: roster, isOwn: true)
                    .id(path)
            }
            ForEach(Array((picked.filter { !$0.isPicture }.map(\.name) + files).enumerated()), id: \.offset) { _, name in
                HStack(spacing: 7) {
                    Image(systemName: "doc")
                        .font(.system(size: 12))
                    Text(name)
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .frame(maxWidth: 280, alignment: .leading)
                .fixedSize()
                .foregroundStyle(color.words(scheme))
                .background(color.fill(scheme), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel("Attached file, \(name)")
            }
        }
    }
}

/// A picture as picked, shown from what was read from disk while it is on its way.
private struct PickedPicture: View {
    let file: PickedFile
    @State private var picture: NSImage?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Group {
            if let picture {
                Image(nsImage: picture)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: min(picture.size.width, 320), maxHeight: 320)
            } else {
                theme.codeBlock.frame(width: 160, height: 110)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
        .task { picture = await PictureMaker.shared.picture(from: file.data, noLargerThan: 800) }
        .accessibilityLabel("Picture, \(file.name)")
    }
}
