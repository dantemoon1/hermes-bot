import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Where something is said to a group, at the foot of its chat: the plus for files where the
/// gateway takes them, what is attached above the words, and the menu of the group's bots
/// while a name is typed after an @.
struct GroupComposer: View {
    let group: GroupChat
    @Bindable var room: GroupRoom
    let roster: RosterModel
    /// Whether the bots to name are shown over the box.
    var namesShown: (Bool) -> Void = { _ in }
    @FocusState private var typing: Bool
    /// Shift-Return is adding a line.
    @State private var asksForLine = false
    @Environment(\.colorScheme) private var scheme

    /// The handles that answer to a name typed at the end of the box, Everyone last.
    private var mentions: [String] {
        guard let typed = GroupMention.typing(in: room.draft) else { return [] }
        return GroupMention.choices(for: typed, in: group) { roster.name(of: $0) }
    }

    /// Something to send: words, or files all read in. While a file is still being read
    /// nothing goes.
    private var hasWords: Bool {
        room.filesBeingRead == 0 && (!room.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !room.attachments.isEmpty)
    }

    private var takesFiles: Bool { roster.groupState.support?.takesFiles == true }

    /// What Return names: the bot whose handle is typed in full, or else the first that answers.
    private func returnChoice(for draft: String) -> String? {
        guard let typed = GroupMention.typing(in: draft) else { return nil }
        let choices = GroupMention.choices(for: typed, in: group) { roster.name(of: $0) }
        return choices.first { $0.lowercased() == typed.lowercased() } ?? choices.first
    }

    private func choose(_ handle: String) {
        room.draft = GroupMention.finish(room.draft, with: handle)
        typing = true
    }

    private var canRecord: Bool {
        room.draft.isEmpty && room.attachments.isEmpty && room.filesBeingRead == 0 &&
            !room.status.isWorking && room.status.approvals.isEmpty && !room.isStopping &&
            roster.runsGroups && !roster.isDeleting(group)
    }

    private func attachVoice(_ clip: VoiceClip) {
        guard takesFiles, room.canAttach else { return }
        room.attach([clip.url])
        clip.keepWhileReading { [room] in room.filesBeingRead > 0 }
    }

    var body: some View {
        let theme = Theme(scheme)
        let canStop = room.status.isWorking && !hasWords
        GlassEffectContainer(spacing: 8) {
            VoiceComposer(voice: .draft(for: room), key: "group:\(group.id)", roster: roster,
                          available: { canRecord },
                          typing: typing, send: { words, accepted in
                              room.draft = words
                              roster.send(in: group, onAccepted: accepted)
                              return room.draft.isEmpty
                          },
                          keep: { room.draft = $0 }, canAttach: takesFiles && room.canAttach, attach: attachVoice) {
                ordinary(theme, canStop: canStop)
            }
            .id(ObjectIdentifier(room))
        }
        // The bots to name float above the box, over the chat.
        .overlay(alignment: .top) {
            Group {
                if !mentions.isEmpty {
                    GroupMentionMenu(handles: mentions, group: group, roster: roster, choose: choose)
                        .padding(.leading, takesFiles ? 56 : 0)
                }
            }
            .alignmentGuide(.top) { $0[.bottom] + 8 }
        }
        .onChange(of: mentions.isEmpty, initial: true) { namesShown(!mentions.isEmpty) }
        .chatColumn()
        .padding(.top, 6)
        .padding(.bottom, 8)
        // Return in this box is a new line, which would close the menu and name no one: with
        // the menu open it names the bot typed, or the first, and adds no line. Not Shift-Return.
        .onChange(of: room.draft) { old, new in
            defer { asksForLine = false }
            guard new == old + "\n", !asksForLine, let handle = returnChoice(for: old) else { return }
            room.draft = old
            choose(handle)
        }
    }

    private func ordinary(_ theme: Theme, canStop: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            if takesFiles {
                AttachPlus(
                    canAttach: room.canAttach, mostPictures: GroupFile.mostPerMessage, expect: { room.expect($0) },
                    attach: { room.attach($0, held: $1, lost: $2) }, attachPicture: { room.attach(picture: $0) })
            }
            VStack(alignment: .leading, spacing: 0) {
                if !room.attachments.isEmpty || room.attachProblem != nil {
                    attached(theme)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Message \(ShownText.visible(group.name, oneLine: true))", text: $room.draft, axis: .vertical)
                        .lineLimit(1...6)
                        .font(.system(size: 17))
                        .foregroundStyle(.primary)
                        .focused($typing)
                        .returnSends(typing: $typing, asksForLine: $asksForLine) {
                            if let handle = returnChoice(for: room.draft) { choose(handle) } else if hasWords { roster.send(in: group) }
                        }
                        .padding(.leading, 18)
                        .padding(.vertical, 12)
                    if canStop {
                        round("stop.fill", "Stop", theme) { roster.stop(group) }
                            .disabled(room.isStopping)
                            .opacity(room.isStopping ? 0.35 : 1)
                    } else if hasWords || !room.draft.isEmpty || !room.attachments.isEmpty {
                        // Sends what is written, as the Mac's does: a name is chosen from the menu.
                        round("arrow.up", "Send", theme) { roster.send(in: group) }
                        .disabled(!hasWords)
                        .opacity(hasWords ? 1 : 0.35)
                    } else if canRecord {
                        VoiceMicrophone(theme: theme)
                    }
                }
            }
            .frame(minHeight: 48)
            // Liquid Glass, with the plus beside it, as Messages has them; what is typed stays
            // readable over whatever scrolls under it. Still to a touch: it is typed in.
            .floating(in: RoundedRectangle(cornerRadius: 24, style: .continuous), theme: theme, glass: true, interactive: false)
        }
    }

    private func round(_ symbol: String, _ label: String, _ theme: Theme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "stop.fill" ? 12 : 15, weight: .semibold))
                .foregroundStyle(theme.canvas)
                .frame(width: 34, height: 34)
                .background(theme.text, in: Circle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 7)
        .padding(.bottom, 7)
        .accessibilityLabel(label)
    }

    /// What is attached, above the words, and why something could not be.
    private func attached(_ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !room.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(room.attachments) { file in
                            PickedChip(file: file) { room.attachments.removeAll { $0.id == file.id } }
                        }
                    }
                    .padding(.top, 6)
                    .padding(.trailing, 6)
                }
            }
            if let problem = room.attachProblem {
                Text(problem)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 10)
    }
}

/// The group's bots to name, while a name is typed after an @: faces, names and handles in
/// the look of a bot's chat's menu, Everyone last. A tap puts the handle in.
struct GroupMentionMenu: View {
    let handles: [String]
    let group: GroupChat
    let roster: RosterModel
    let choose: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        // Five rows and part of a sixth in sight at most; more scroll. Its height is said outright: the overlay
        // it floats in offers only the box's.
        ScrollView {
        VStack(spacing: 0) {
            ForEach(Array(handles.enumerated()), id: \.element) { index, handle in
                let seat = group.members.first { $0.handle == handle }
                let name = seat.map { roster.name(of: $0) } ?? "Everyone"
                Button { choose(handle) } label: {
                    HStack(spacing: 12) {
                        Group {
                            if let seat, let look = roster.look(ofMember: seat.id, in: group) {
                                BotAvatar(look, size: 26)
                            } else {
                                Image(systemName: "person.2")
                                    .font(.system(size: 14))
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                        .frame(width: 26, height: 26)
                        Text(verbatim: ShownText.visible(name, oneLine: true))
                            .font(.system(size: 17))
                            .foregroundStyle(theme.text)
                        Text(verbatim: "@\(handle)")
                            .font(.system(size: 15))
                            .foregroundStyle(theme.secondaryText)
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(name), @\(handle)")
                if index < handles.count - 1 {
                    theme.hairline.frame(height: 1).padding(.leading, 52)
                }
            }
        }
        .padding(.vertical, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(CGFloat(handles.count) * 48 + CGFloat(max(handles.count - 1, 0)) + 8, 276))
        .background(theme.raised, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 12, y: 4)
    }
}
