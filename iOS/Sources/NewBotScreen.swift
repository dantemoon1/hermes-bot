import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

struct NewBotScreen: View {
    let roster: RosterModel
    let made: (Bot.ID) -> Void
    @State private var draft: NewBotDraft?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let theme = Theme(scheme)
        NavigationStack {
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(BotStarter.allCases) { starter in
                        Button { draft = NewBotDraft(starter, among: roster.bots) } label: {
                            HStack(spacing: 16) {
                                BotAvatar(starter.look, size: 52).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(starter.title).font(.headline)
                                    Text(starter.summary).font(.subheadline).foregroundStyle(theme.secondaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(theme.secondaryText)
                            }
                            .multilineTextAlignment(.leading)
                            .padding(.vertical, 10).contentShape(Rectangle())
                        }
                    }
                    Button { draft = NewBotDraft(nil, among: roster.bots) } label: {
                        Label("Create your own", systemImage: "plus")
                            .font(.headline).frame(minHeight: 44).padding(.horizontal, 18)
                            .background(theme.bubble, in: Capsule())
                    }.padding(.top, 22)
                }
                .buttonStyle(.plain).foregroundStyle(theme.text)
                .frame(maxWidth: 460).padding(.horizontal, 24).padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
            .background(theme.canvas)
            .navigationTitle("New Bot").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .navigationDestination(isPresented: Binding(get: { draft != nil }, set: { if !$0 { draft = nil } })) {
                if let draft {
                    ReviewBot(roster: roster, draft: draft) { id in
                        dismiss()
                        if let id { made(id) }
                    }
                }
            }
        }
        .interactiveDismissDisabled(draft?.busy == true)
    }
}

private struct ReviewBot: View {
    let roster: RosterModel
    @Bindable var draft: NewBotDraft
    let finish: (Bot.ID?) -> Void
    @State private var changing = false
    @FocusState private var naming: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        ScrollView {
            VStack(spacing: 0) {
                if draft.starter == nil {
                    BotAvatar(draft.look, size: 100, isWorking: draft.busy)
                    TextField("Name", text: $draft.name)
                        .font(.system(size: 22, weight: .semibold))
                        .multilineTextAlignment(.center).submitLabel(.done).focused($naming)
                        .onSubmit { create() }
                        .disabled(draft.locked).padding(.top, 18)
                        .accessibilityLabel("Bot name")
                    FacePicker(look: $draft.look).padding(.top, 20).disabled(draft.locked)
                } else {
                    Button { naming = false; changing.toggle() } label: {
                        VStack(spacing: 0) {
                            BotAvatar(draft.look, size: 100, isWorking: draft.busy)
                            Text(changing ? "Done" : "Change face").font(.subheadline.weight(.medium))
                                .foregroundStyle(theme.secondaryText).frame(minHeight: 44)
                        }
                    }.buttonStyle(.plain).accessibilityLabel(changing ? "Done" : "Change face")
                    if changing {
                        FacePicker(look: $draft.look).padding(.vertical, 12).disabled(draft.locked)
                    }
                    VStack(alignment: .leading, spacing: 18) {
                        field("Name", text: $draft.name, theme: theme, axis: .horizontal)
                            .focused($naming).submitLabel(.done)
                        field("About", text: $draft.about, theme: theme)
                        field("Personality", text: $draft.personality, theme: theme)
                    }
                    .padding(.top, 12).disabled(draft.locked)
                }
                if let problem = draft.problem ?? (roster.cannotMakeBots ? "This gateway can't make bots." : nil) {
                    Text(problem).font(.subheadline).foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center).padding(.top, 16)
                }
            }
            .disabled(draft.busy)
            .frame(maxWidth: 460).padding(.horizontal, 24).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(theme.canvas)
        .navigationTitle("New Bot").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(draft.locked)
        .toolbar {
            if draft.locked && !draft.busy {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { finish(nil) } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(draft.button, action: create).disabled(!draft.canFinish(in: roster))
            }
        }
        .onAppear { naming = draft.starter == nil }
    }

    private func field(_ title: String, text: Binding<String>, theme: Theme, axis: Axis = .vertical) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold)).padding(.leading, 4)
            TextField(title, text: text, axis: axis)
                .padding(15).frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.bubble, in: .rect(cornerRadius: 18))
                .accessibilityLabel(title)
        }
    }

    private func create() {
        Task { if let id = await draft.finish(in: roster) { finish(id) } }
    }
}

/// A shape and a colour from our set.
struct FacePicker: View {
    @Binding var look: AvatarLook
    /// The main bot's, which may be winged Hermie, first; no other bot's may.
    var isMain = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 18) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 10) {
                ForEach(isMain ? [.hermie] + AvatarShape.crew : AvatarShape.crew, id: \.self) { shape in
                    Button { look.shape = shape } label: {
                        BotAvatar(AvatarLook(shape: shape, color: look.color), size: 40)
                            .frame(width: 56, height: 56)
                            .background(theme.chosen.opacity(look.shape == shape ? 1 : 0), in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(shape.rawValue.capitalized)
                    .accessibilityAddTraits(look.shape == shape ? .isSelected : [])
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 6), spacing: 10) {
                ForEach(AvatarColor.allCases, id: \.self) { color in
                    Button { look.color = color } label: {
                        Circle()
                            .fill(color.fill(scheme))
                            .frame(width: 30, height: 30)
                            .padding(5)
                            .overlay(Circle().strokeBorder(theme.text.opacity(look.color == color ? 1 : 0), lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(color.rawValue.capitalized)
                    .accessibilityAddTraits(look.color == color ? .isSelected : [])
                }
            }
        }
    }
}
