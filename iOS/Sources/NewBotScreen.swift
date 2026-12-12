import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Making a bot: its face, a name, and Create.
struct NewBotScreen: View {
    let roster: RosterModel
    /// The bot was made: its chat is opened.
    let made: (Bot.ID) -> Void
    @State private var name = ""
    @State private var look = AvatarLook(seed: UUID().uuidString)
    @State private var isCreating = false
    @State private var problem: String?
    /// A bot an earlier try made without saving its name and face.
    @State private var unnamed: String?
    @State private var isConfirmed = true
    @FocusState private var isNaming: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    private var canCreate: Bool {
        !isCreating && !roster.cannotMakeBots && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let theme = Theme(scheme)
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    BotAvatar(look, size: 104, isWorking: isCreating)
                        .padding(.top, 20)
                    TextField("Name", text: $name)
                        .font(.system(size: 22, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .submitLabel(.done)
                        .focused($isNaming)
                        .onSubmit(create)
                        .disabled(isCreating || unnamed != nil)
                        .padding(.top, 18)
                    FacePicker(look: $look)
                        .padding(.top, 24)
                        .disabled(isCreating)
                    if let problem = roster.cannotMakeBots ? "This gateway can't make bots." : problem {
                        Text(problem)
                            .font(.system(size: 14))
                            .foregroundStyle(theme.secondaryText)
                            .multilineTextAlignment(.center)
                            .padding(.top, 16)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(theme.canvas)
            .navigationTitle("New Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Not while the bot is being made: it would be made all the same.
                    Button("Cancel") { dismiss() }.disabled(isCreating)
                }
                // In the bar, where the keyboard never covers it.
                ToolbarItem(placement: .confirmationAction) {
                    Button(isCreating ? (unnamed != nil && isConfirmed ? "Saving…" : "Creating…") : unnamed == nil ? "Create" : "Try Again", action: create)
                        .disabled(!canCreate)
                }
            }
        }
        .interactiveDismissDisabled(isCreating)
        .onAppear { isNaming = true }
    }

    private func create() {
        guard canCreate else { return }
        isCreating = true
        problem = nil
        Task {
            defer { isCreating = false }
            switch await roster.createBot(named: name, look: look, finishing: unnamed, isConfirmed: isConfirmed) {
            case .made:
                dismiss()
                if let id = roster.selectedID { made(id) }
            case .failed(let why):
                unnamed = nil
                isConfirmed = true
                problem = why.isEmpty ? nil : why
            case .madeButUnnamed(let id, let why):
                unnamed = id
                isConfirmed = true
                problem = why
            case .unconfirmed(let id, let why):
                unnamed = id
                isConfirmed = false
                problem = why
            }
        }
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
