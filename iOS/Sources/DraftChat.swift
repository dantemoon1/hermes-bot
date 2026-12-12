import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// A new chat, blank until its first message makes it on the gateway; then the same screen
/// shows the chat it became, the answer arriving in it, with nothing read again.
struct DraftChatScreen: View {
    let roster: RosterModel
    /// The model the new chat was opened on, which the chat it becomes takes over.
    let model: ChatModel
    /// The chat it became, kept should it leave the list (archived, deleted) a moment
    /// before its screen goes.
    @State private var became: RegularChat?

    var body: some View {
        let made = roster.regularChat(holding: model)
        ChatScreen(roster: roster, target: (made ?? became).map(ChatTarget.init) ?? .draft())
            .onChange(of: made, initial: true) { if let made { became = made } }
    }
}

/// What a new chat shows before anything is said in it: its name, and the model and
/// reasoning it will be made with, as the Mac's draft has them.
struct DraftChatStart: View {
    let roster: RosterModel
    @State private var options: ModelOptions?
    @State private var optionsRead = false
    @State private var defaultReasoning: ReasoningLevel?
    @State private var isPickingModel = false
    /// The roster's asks for the model picker as last seen here: a bare `/model` typed in
    /// the new chat opens the picker.
    @State private var modelAsksSeen: Int
    @State private var picksWhenRead = false
    @Environment(\.colorScheme) private var scheme

    init(roster: RosterModel) {
        self.roster = roster
        _modelAsksSeen = State(initialValue: roster.modelPickAsks)
    }

    private var state: RegularChatsState { roster.regularState }

    private var shownModel: ModelChoice? {
        if let picked = state.draftModel { return picked }
        if let current = options?.current { return current }
        if let main = roster.mainBot, let model = main.model, !model.isEmpty, let provider = main.provider, !provider.isEmpty {
            return ModelChoice(provider: provider, model: model)
        }
        return nil
    }

    private var capabilities: ModelCapabilities? { shownModel.flatMap { options?.capabilities(of: $0) } }

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 14) {
            Text("New Chat")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(theme.text)
            if let options, !state.cannotPickModel {
                HStack(spacing: 8) {
                    Button { isPickingModel = true } label: {
                        pill(shownModel?.model ?? roster.mainBot?.model ?? "Choose Model", theme)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Model")
                    .accessibilityValue(shownModel?.model ?? "")
                    .sheet(isPresented: $isPickingModel) {
                        ModelPickerScreen(options: options, current: shownModel) { choice in
                            choose(choice, in: options)
                            isPickingModel = false
                        }
                    }
                    if let capabilities, capabilities.reasoning, !roster.cannotSetReasoning, !state.cannotSetReasoning,
                       let level = state.draftReasoning ?? defaultReasoning ?? ReasoningLevel.choices(for: capabilities, keeping: nil).first {
                        Menu {
                            ForEach(ReasoningLevel.choices(for: capabilities, keeping: level), id: \.self) { choice in
                                Toggle(choice.title, isOn: Binding(get: { choice == level }, set: { if $0 { state.draftReasoning = choice } }))
                            }
                        } label: {
                            pill("Reasoning: \(level.title)", theme)
                        }
                        // Whole: the model's name is what gives way.
                        .fixedSize()
                        .buttonStyle(.plain)
                        .accessibilityLabel("Reasoning")
                        .accessibilityValue(level.title)
                    }
                }
            }
        }
        .task(id: roster.loadCount) {
            (options, defaultReasoning, optionsRead) = (nil, nil, false)
            async let readOptions = roster.modelOptions(for: .draft())
            async let readReasoning = roster.reasoning(of: .draft())
            let (read, level) = await (readOptions, readReasoning)
            guard !Task.isCancelled else { return }
            (options, defaultReasoning, optionsRead) = (read, level, true)
            if picksWhenRead {
                picksWhenRead = false
                if options != nil, !state.cannotPickModel, !Wide.paletteIsOpen { isPickingModel = true }
            }
        }
        .onChange(of: roster.modelPickAsks) { _, asks in
            guard asks > modelAsksSeen else { return }
            modelAsksSeen = asks
            // Only from this new chat, the one in front.
            guard roster.detailsAskedFrom == ChatTarget.draft().id, !state.cannotPickModel else { return }
            if options != nil { isPickingModel = true } else if !optionsRead { picksWhenRead = true }
        }
    }

    /// The model for the chat to be made with, and a reasoning level it can take.
    private func choose(_ choice: ModelChoice, in options: ModelOptions) {
        state.draftModel = choice
        if let capabilities = options.capabilities(of: choice), capabilities.reasoning {
            if let level = state.draftReasoning ?? defaultReasoning {
                let valid = ReasoningLevel.choices(for: capabilities, keeping: level)
                if !valid.contains(level), let first = valid.first { state.draftReasoning = first }
            }
        } else if options.capabilities(of: choice)?.reasoning == false {
            state.draftReasoning = nil
        }
    }

    private func pill(_ text: String, _ theme: Theme) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: text)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
        }
        .font(.system(size: 15))
        .foregroundStyle(theme.secondaryText)
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(theme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.hairline.opacity(theme.isDark ? 1 : 0.6)))
        .contentShape(Capsule())
    }
}
