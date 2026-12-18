import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

struct NewBotView: View {
    let roster: RosterModel
    let close: () -> Void
    @State private var draft: NewBotDraft?
    @State private var changing = false
    @FocusState private var isNaming: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 0) {
            HStack {
                if let draft, !draft.locked {
                    Button {
                        self.draft = nil
                        changing = false
                    } label: {
                        Image(systemName: "chevron.left").frame(width: 24, height: 28).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Back")
                }
                Text("Create New Bot").font(.system(size: 14, weight: .semibold))
                Spacer()
                WhenHovered { hovered in
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(hovered ? theme.text : theme.secondaryText)
                            .frame(width: 28, height: 28)
                            .background(theme.hover.opacity(hovered ? 1 : 0), in: Circle())
                            .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close").disabled(draft?.busy == true)
            }
            .padding(.leading, 18).padding(.trailing, 10).frame(height: 52)
            theme.hairline.frame(height: 1)
            if let draft {
                review(draft, theme)
            } else {
                VStack(spacing: 4) {
                    ForEach(BotStarter.allCases) { starter in
                        WhenHovered { hovered in
                            Button { draft = NewBotDraft(starter, among: roster.bots) } label: {
                                HStack(spacing: 14) {
                                    BotAvatar(starter.look, size: 44)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(starter.title).font(.system(size: 14, weight: .semibold))
                                        Text(starter.summary).foregroundStyle(theme.secondaryText)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(theme.secondaryText)
                                }
                                .padding(.vertical, 9).padding(.horizontal, 12)
                                .background(theme.hover.opacity(hovered ? 1 : 0), in: .rect(cornerRadius: 12))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                    Button { draft = NewBotDraft(nil, among: roster.bots) } label: {
                        Label("Create your own", systemImage: "plus")
                    }
                    .buttonStyle(PillButtonStyle(isPrimary: false)).padding(.vertical, 14)
                }
                .padding(12)
                .avatarsFollowPointer()
            }
        }
        .frame(width: 400)
        .foregroundStyle(theme.text)
        .background(theme.control, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.hairline))
        .compositingGroup()
        .shadow(color: .black.opacity(0.25), radius: 30, y: 10)
    }

    @ViewBuilder private func review(_ value: NewBotDraft, _ theme: Theme) -> some View {
        @Bindable var draft = value
        ScrollView {
            VStack(spacing: 0) {
                BotAvatar(draft.look, size: 88, isWorking: draft.busy)
                    .avatarsFollowPointer().accessibilityHidden(true)
                    .onTapGesture { if draft.starter != nil { changing.toggle() } }
                if draft.starter != nil {
                    Button(changing ? "Done" : "Change face") { changing.toggle() }
                        .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.secondaryText).padding(.top, 6)
                    if changing {
                        FacePicker(look: $draft.look, isCompact: true).padding(.top, 16).disabled(draft.locked)
                    }
                }
                TextField("Name your Bot", text: $draft.name)
                    .textFieldStyle(.plain).font(.system(size: 14))
                    .multilineTextAlignment(.center).focused($isNaming)
                    .onSubmit { create(draft) }.disabled(draft.locked)
                    .frame(height: 36).padding(.horizontal, 12)
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(theme.hairline))
                    .padding(.top, 18)
                if draft.starter == nil {
                    FacePicker(look: $draft.look).padding(.top, 20).disabled(draft.locked)
                }
                if draft.starter != nil {
                    VStack(alignment: .leading, spacing: 16) {
                        field("About", $draft.about, theme)
                        field("Personality", $draft.personality, theme)
                    }.padding(.top, 18).disabled(draft.locked)
                }
                if let problem = draft.problem {
                    Text(problem).font(.system(size: 12)).foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 14)
                }
            }
            .padding(18).disabled(draft.busy || roster.cannotMakeBots)
        }
        .frame(maxHeight: 484)
        .scrollBounceBehavior(.basedOnSize)
        .task {
            if draft.starter == nil {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                isNaming = true
            }
        }
        theme.hairline.frame(height: 1)
        HStack(spacing: 8) {
            Spacer()
            Button(draft.locked ? "Close" : "Cancel", action: close)
                .buttonStyle(PillButtonStyle(isPrimary: false)).disabled(draft.busy)
            Button(draft.button) { create(draft) }
                .buttonStyle(PillButtonStyle(isPrimary: true))
                .disabled(!draft.canFinish(in: roster)).keyboardShortcut(.defaultAction)
        }.padding(.horizontal, 14).frame(height: 58)
    }

    private func field(_ title: String, _ text: Binding<String>, _ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 13, weight: .semibold))
            TextField(title, text: text, axis: .vertical)
                .textFieldStyle(.plain).padding(11).frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(theme.hairline))
        }
    }

    private func create(_ draft: NewBotDraft) {
        Task { if await draft.finish(in: roster) != nil { close() } }
    }
}

/// The pills at the foot of a dialog. The one that goes ahead is filled.
struct PillButtonStyle: ButtonStyle {
    let isPrimary: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let theme = Theme(scheme)
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(!isEnabled ? theme.secondaryText : isPrimary ? theme.canvas : theme.text)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(!isEnabled ? theme.surface : isPrimary ? theme.text : theme.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(isPrimary && isEnabled ? .clear : theme.hairline))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// The shapes and colours a bot's face is chosen from.
struct FacePicker: View {
    @Binding var look: AvatarLook
    /// Smaller, to fit a narrow pane.
    var isCompact = false
    /// The main bot's, which may be winged Hermie, first; no other bot's may.
    var isMain = false
    @Environment(\.colorScheme) private var scheme

    /// How large a winged face is drawn beside the others: so far his wings keep about
    /// the room from the selection ring that the other faces keep (4 to 5 points).
    static let wingedScale: CGFloat = 0.9

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: isCompact ? 16 : 20) {
            grid(isMain ? [.hermie] + AvatarShape.crew : AvatarShape.crew, columns: 5, spacing: isCompact ? 10 : 14) { shape in
                choice(isChosen: look.shape == shape, label: shape.rawValue, ring: RoundedRectangle(cornerRadius: 10), gap: 4, theme) {
                    look.shape = shape
                } content: {
                    let side: CGFloat = isCompact ? 30 : 36
                    // Hermie's wings reach past where the other faces end, up into the ring's
                    // corners, so he is drawn a little smaller in the same room.
                    BotAvatar(AvatarLook(shape: shape, color: look.color), size: shape.hasWings ? side * Self.wingedScale : side)
                        .frame(width: side, height: side)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Shape")

            grid(AvatarColor.allCases, columns: 6, spacing: isCompact ? 10 : 12) { color in
                choice(isChosen: look.color == color, label: color.rawValue, ring: Circle(), gap: 3, theme) {
                    look.color = color
                } content: {
                    Circle().fill(color.fill(scheme)).frame(width: 22, height: 22)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Colour")
        }
    }

    /// Rows of at most `columns`, each centred, as the reference wraps its choices.
    private func grid<Item: Hashable>(
        _ items: [Item], columns: Int, spacing: CGFloat, @ViewBuilder cell: @escaping (Item) -> some View
    ) -> some View {
        let rows = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
        return VStack(spacing: spacing) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: spacing) {
                    ForEach(row, id: \.self) { cell($0) }
                }
            }
        }
    }

    private func choice(
        isChosen: Bool, label: String, ring: some InsettableShape, gap: CGFloat, _ theme: Theme,
        action: @escaping () -> Void, @ViewBuilder content: () -> some View
    ) -> some View {
        Button(action: action) {
            content()
                .padding(gap)
                .overlay(ring.strokeBorder(theme.secondaryText.opacity(isChosen ? 0.7 : 0), lineWidth: 1.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
