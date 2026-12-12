import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

extension EnvironmentValues {
    /// Goes to a regular chat on the lists' stack, as a branch made from its details does.
    @Entry var openChat: ((String) -> Void)? = nil
}

/// Everything about a regular chat beyond its messages, pushed from its title as a bot's
/// details are: its title and when it began, the model and reasoning it runs with (this
/// chat's own, never the main bot's), its usage, and Branch, Archive and Delete. The Mac's
/// chat details pane.
struct ChatDetailsScreen: View {
    let chat: RegularChat
    let roster: RosterModel
    let startsRenaming: Bool
    let startsPickingModel: Bool
    @Environment(DetailsAsk.self) private var asks
    @Environment(\.openChat) private var openChat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    /// The title as last asked for, so leaving the field and closing the screen ask once.
    @State private var asked: String
    @State private var titlesSaving = 0
    @State private var renames = 0
    @FocusState private var isNaming: Bool
    @State private var problem: String?

    @State private var models: ModelOptions?
    @State private var modelsReadBefore = 0
    @State private var chosenModel: ModelChoice?
    @State private var savedReasoning: ReasoningLevel?
    @State private var chosenReasoning: ReasoningLevel?
    @State private var modelsSaving = 0
    @State private var reasoningsSaving = 0
    @State private var modelChoices = 0
    @State private var reasoningChoices = 0
    @State private var settingProblem: String?
    @State private var isPickingModel = false
    /// The picker is on screen, from asking for it until it has gone: an alert asked for
    /// meanwhile waits for it to go.
    @State private var pickerUp = false
    @State private var pendingConfirm: (asking: Confirming, choice: Int)?
    @State private var confirming: Confirming?

    @State private var usage: ChatUsage?
    @State private var usageReads = 0
    @State private var isBranching = false
    @State private var isConfirmingDelete = false
    /// A change from the Chat card that did not stay: what it was, and why.
    @State private var trouble: (what: String, why: String)?

    struct Confirming: Equatable {
        let choice: ModelChoice
        let message: String
        let token: String?
    }

    init(chat: RegularChat, roster: RosterModel, startsRenaming: Bool = false, startsPickingModel: Bool = false) {
        self.chat = chat
        self.roster = roster
        self.startsRenaming = startsRenaming
        self.startsPickingModel = startsPickingModel
        let shown = roster.rowTitle(for: chat)
        _title = State(initialValue: shown)
        _asked = State(initialValue: shown)
    }

    /// The chat as the roster holds it now, which follows changes made elsewhere.
    private var held: RegularChat { roster.regularChats.first { $0.id == chat.id } ?? chat }
    private var target: ChatTarget { ChatTarget(held) }
    private var savedTitle: String { roster.rowTitle(for: held) }
    private var isGoing: Bool { roster.regularState.deletingIDs.contains(chat.id) }
    /// A sheet or an alert of these details' is up.
    private var isOver: Bool {
        isPickingModel || pickerUp || confirming != nil || isConfirmingDelete || trouble != nil
    }
    private var state: RegularChatsState { roster.regularState }

    /// The model the chat runs on as last saved: the one saved from here, else the one the
    /// gateway stores for it, as the Mac's pane reads it.
    private var savedModel: ModelChoice? {
        let readIsNewest = models != nil && roster.modelSaves(of: target) == modelsReadBefore
        if let name = held.model, !name.isEmpty, let models {
            // Two providers may offer one model: the chat's own is the one saved from here,
            // else the one the gateway stores for it, and only then the first that has it.
            let having = models.providers.filter { $0.models.contains(name) }
            if let saved = state.modelSaved[chat.id], saved.model == name,
               let provider = having.first(where: { $0.isCalled(saved.provider) }) {
                return ModelChoice(provider: provider.slug, model: name)
            }
            if let stored = held.provider, let provider = having.first(where: { $0.isCalled(stored) }) {
                return ModelChoice(provider: provider.slug, model: name)
            }
            if let provider = having.first { return ModelChoice(provider: provider.slug, model: name) }
        }
        return readIsNewest ? models?.current : nil
    }

    private var shownModel: ModelChoice? { chosenModel ?? savedModel }

    private var startedText: String? {
        (held.startedAt ?? held.lastActive).map { $0.formatted(date: .abbreviated, time: .shortened) }
    }

    var body: some View {
        let theme = Theme(scheme)
        ScrollView {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    TextField("Chat title", text: $title)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(theme.text)
                        .multilineTextAlignment(.center)
                        .submitLabel(.done)
                        .focused($isNaming)
                        .onSubmit { isNaming = false }
                        .padding(.horizontal, 16)
                        .frame(height: 52)
                        .disabled(state.cannotMutate)
                        .accessibilityLabel("Chat title")
                    if let startedText {
                        theme.hairline.frame(height: 1).padding(.horizontal, 16)
                        Text(startedText)
                            .font(.system(size: 16))
                            .foregroundStyle(theme.secondaryText)
                            .frame(height: 48)
                    }
                }
                .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))

                if let problem { note(problem, theme, centred: true) }

                section("Connection", theme)
                card(theme) {
                    VStack(spacing: 0) {
                        row("Gateway", roster.gatewayName ?? "", theme)
                        if let models, !state.cannotPickModel {
                            theme.hairline.frame(height: 1).padding(.leading, 16)
                            modelRow(theme)
                            if let shown = shownModel, let capabilities = models.capabilities(of: shown), capabilities.reasoning,
                               let reasoning = chosenReasoning ?? savedReasoning, !state.cannotSetReasoning {
                                theme.hairline.frame(height: 1).padding(.leading, 16)
                                reasoningRow(reasoning, capabilities, theme)
                            }
                        } else if let model = held.model, !model.isEmpty {
                            theme.hairline.frame(height: 1).padding(.leading, 16)
                            row("Model", model, theme)
                        }
                    }
                }
                if let note = modelsSaving + reasoningsSaving > 0 ? "Saving…"
                    : settingProblem ?? (models != nil && !state.cannotPickModel ? "For this chat" : nil) {
                    self.note(note, theme)
                }

                if let usage, usage.contextFraction != nil || usage.tokens != nil {
                    section("Usage", theme)
                    card(theme) { usageRows(usage, theme) }
                }

                if !state.cannotBranch || !state.cannotMutate {
                    section("Chat", theme)
                    card(theme) {
                        VStack(spacing: 0) {
                            if !state.cannotBranch {
                                action("Branch", symbol: "arrow.triangle.branch", theme, action: branch)
                                    .disabled(isBranching)
                                    .opacity(isBranching ? 0.45 : 1)
                            }
                            if !state.cannotMutate {
                                if !state.cannotBranch { theme.hairline.frame(height: 1).padding(.leading, 52) }
                                action("Archive", symbol: "archivebox", theme, action: archive)
                                theme.hairline.frame(height: 1).padding(.leading, 52)
                                action("Delete", symbol: "trash", destructive: true, theme) { isConfirmingDelete = true }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
            .opacity(isGoing ? 0.4 : 1)
            .disabled(isGoing)
        }
        .scrollDismissesKeyboard(.interactively)
        // The buttons are on glass, and what scrolls up under them goes into the system's
        // edge effect, as under the chat's own bar.
        .safeAreaBar(edge: .top, spacing: 0) { bar(theme).barBackdrop(.top) }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background(theme.canvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: isPickingModel) { if isPickingModel { pickerUp = true } }
        .sheet(isPresented: $isPickingModel, onDismiss: {
            pickerUp = false
            if let waiting = pendingConfirm {
                pendingConfirm = nil
                if waiting.choice == modelChoices { confirming = waiting.asking }
            }
        }) {
            if let models {
                ModelPickerScreen(options: models, current: shownModel) { choice in
                    isPickingModel = false
                    switchModel(to: choice, confirmed: false, token: nil)
                }
            }
        }
        .alert(
            confirming.map { "Switch to \($0.choice.model)?" } ?? "",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { asked in
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("Switch Model") { switchModel(to: asked.choice, confirmed: true, token: asked.token) }
        } message: { asked in
            Text([asked.message, "For this chat."].filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
        .confirmsDelete(
            isPresented: $isConfirmingDelete, title: "Delete “\(savedTitle)”?",
            message: "This conversation is removed from the gateway. This can't be undone."
        ) {
            Task { if let why = await roster.deleteRegularChat(held) { trouble = ("Couldn't delete chat", why) } }
        }
        .alert(trouble?.what ?? "", isPresented: Binding(get: { trouble != nil }, set: { if !$0 { trouble = nil } })) {
            Button("OK") {}
        } message: {
            Text(trouble?.why ?? "")
        }
        .task {
            if startsRenaming {
                // Once the screen has slid in; sooner and the field does not take the caret.
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, !Wide.paletteIsOpen else { return }
                isNaming = true
            }
        }
        .task {
            let target = target
            async let readModels = roster.modelsRead(for: target)
            async let readReasoning = roster.reasoning(of: target)
            let (read, level) = await (readModels, readReasoning)
            (models, modelsReadBefore, savedReasoning) = (read?.options, read?.savesBefore ?? 0, level)
            readUsage()
            if startsPickingModel, models != nil, !state.cannotPickModel, !isGoing {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, !state.cannotPickModel, !isGoing, !Wide.paletteIsOpen else { return }
                isPickingModel = true
            }
        }
        // Saved from the message box (`/reasoning high`) while this screen is open.
        .onChange(of: state.reasoningSaved[target.key]) { _, saved in
            if let saved, reasoningsSaving == 0 { savedReasoning = saved }
        }
        .onChange(of: roster.isWorking(target)) { if !roster.isWorking(target) { readUsage() } }
        .onChange(of: held.lastActive) { readUsage() }
        .onChange(of: isNaming) { if !isNaming { rename() } }
        .onChange(of: savedTitle) { old, new in
            // Renamed elsewhere while this is open, with nothing typed or on its way.
            if !isNaming, titlesSaving == 0, title == old, asked == old { (title, asked) = (new, new) }
        }
        // The chat under details is not being looked at.
        .onAppear { asks.isShowing = true }
        .onChange(of: isOver) { asks.hasSheet = isOver }
        .onDisappear {
            (asks.isShowing, asks.hasSheet) = (false, false)
            rename()
            pendingConfirm = nil
        }
    }

    private func bar(_ theme: Theme) -> some View {
        GlassEffectContainer { HStack {
            DetailsBack { dismiss() }
            Spacer()
            DetailsClose()
        } }
        .environment(\.glassControls, true)
        .padding(.horizontal, 16)
        .clearOfWindowButtons()
        .padding(.top, 6)
        .padding(.bottom, 14)
    }

    private func modelRow(_ theme: Theme) -> some View {
        let value = shownModel?.model ?? (held.model.flatMap { $0.isEmpty ? nil : $0 } ?? "Choose")
        return Button { isPickingModel = true } label: {
            HStack(spacing: 12) {
                Text("Model").foregroundStyle(theme.text)
                Spacer(minLength: 8)
                Text(verbatim: value)
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
            }
            .font(.system(size: 17))
            .padding(.horizontal, 16)
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(DetailsRowStyle())
        .accessibilityLabel("Model")
        .accessibilityValue(value)
    }

    private func reasoningRow(_ level: ReasoningLevel, _ capabilities: ModelCapabilities, _ theme: Theme) -> some View {
        Menu {
            ForEach(ReasoningLevel.choices(for: capabilities, keeping: level), id: \.self) { choice in
                Toggle(choice.title, isOn: Binding(get: { choice == level }, set: { if $0 { think(choice) } }))
            }
        } label: {
            HStack(spacing: 12) {
                Text("Reasoning").foregroundStyle(theme.text)
                Spacer(minLength: 8)
                Text(level.title).foregroundStyle(theme.secondaryText)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
            }
            .font(.system(size: 17))
            .padding(.horizontal, 16)
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(DetailsRowStyle())
        // Not while a model is on its way: what it can do is not settled until then.
        .disabled(modelsSaving > 0)
        .accessibilityLabel("Reasoning")
        .accessibilityValue(level.title)
    }

    private func action(_ label: String, symbol: String, destructive: Bool = false, _ theme: Theme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 17))
                    .foregroundStyle(destructive ? Color.red : theme.secondaryText)
                    .frame(width: 22)
                Text(label)
                    .foregroundStyle(destructive ? Color.red : theme.text)
                Spacer(minLength: 0)
            }
            .font(.system(size: 17))
            .padding(.horizontal, 16)
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(DetailsRowStyle())
    }

    /// Saves the model chosen for this chat, showing it at once and going back if it isn't saved.
    private func switchModel(to choice: ModelChoice, confirmed: Bool, token: String?) {
        guard confirmed || choice != shownModel else { return }
        chosenModel = choice
        settingProblem = nil
        modelChoices += 1
        modelsSaving += 1
        let this = modelChoices
        let target = target
        Task {
            let outcome = await roster.setModel(choice, for: target, confirmed: confirmed, confirmToken: token)
            modelsSaving -= 1
            guard modelChoices == this else { return }
            switch outcome {
            case .saved:
                if savedModel == choice { chosenModel = nil }
            case .needsConfirming(let said, let token):
                chosenModel = nil
                let asking = Confirming(choice: choice, message: said, token: token)
                if pickerUp { pendingConfirm = (asking, this) } else { confirming = asking }
            case .failed(let why):
                chosenModel = nil
                settingProblem = why
            }
        }
    }

    /// Saves how hard Hermes thinks in this chat.
    private func think(_ level: ReasoningLevel) {
        guard level != (chosenReasoning ?? savedReasoning) else { return }
        chosenReasoning = level
        settingProblem = nil
        reasoningChoices += 1
        reasoningsSaving += 1
        let this = reasoningChoices
        let target = target
        Task {
            let why = await roster.setReasoning(level, for: target)
            reasoningsSaving -= 1
            if why == nil { savedReasoning = level }
            guard reasoningChoices == this else { return }
            chosenReasoning = nil
            settingProblem = why
        }
    }

    private func rename() {
        let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, wanted != asked, !isGoing, !state.cannotMutate else {
            title = asked
            return
        }
        (title, asked) = (wanted, wanted)
        titlesSaving += 1
        renames += 1
        let this = renames
        let chat = held
        Task {
            let why = await roster.renameRegularChat(chat, to: wanted)
            titlesSaving -= 1
            guard renames == this else { return }
            problem = why
            if why != nil {
                asked = savedTitle
                if title == wanted { title = asked }
            }
        }
    }

    /// Makes a copy of the chat to go on from, and opens it.
    private func branch() {
        guard !isBranching else { return }
        isBranching = true
        let chat = held
        Task {
            let why = await roster.branchRegularChat(chat)
            isBranching = false
            if let why {
                trouble = ("Couldn't branch \(savedTitle)", why)
            } else if let id = roster.chatSelection?.sessionID, id != chat.id {
                openChat?(id)
            }
        }
    }

    private func archive() {
        let chat = held
        Task {
            // Archived, the chat leaves the list, and its screen goes with it.
            if let why = await roster.archiveRegularChat(chat) { trouble = ("Couldn't archive \(savedTitle)", why) }
        }
    }

    private func readUsage() {
        usageReads += 1
        let this = usageReads
        let target = target
        Task {
            let read = await roster.usage(of: target)
            if usageReads == this { usage = read }
        }
    }

    @ViewBuilder
    private func usageRows(_ usage: ChatUsage, _ theme: Theme) -> some View {
        VStack(spacing: 0) {
            if let fraction = usage.contextFraction, let used = usage.contextUsed, let max = usage.contextMax {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        Text("Context").foregroundStyle(theme.text)
                        Spacer(minLength: 8)
                        Text("\(BotDetailsScreen.count(used)) / \(BotDetailsScreen.count(max)) · \(Int((fraction * 100).rounded()))%")
                            .foregroundStyle(theme.secondaryText)
                            .monospacedDigit()
                    }
                    // Grey, and the colour of the words when nearly full: never red or amber.
                    GeometryReader { space in
                        ZStack(alignment: .leading) {
                            Capsule().fill(theme.hairline)
                            Capsule()
                                .fill(fraction >= 0.85 ? theme.text : theme.secondaryText)
                                .frame(width: Swift.max(4, space.size.width * fraction))
                        }
                    }
                    .frame(height: 4)
                }
                .font(.system(size: 17))
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Context")
                .accessibilityValue("\(Int((fraction * 100).rounded())) percent full")
            }
            if let tokens = usage.tokens {
                if usage.contextFraction != nil { theme.hairline.frame(height: 1).padding(.leading, 16) }
                row("Tokens used", BotDetailsScreen.count(tokens), theme)
                    .accessibilityHint("Since this chat last started on the gateway")
            }
        }
    }

    private func section(_ title: String, _ theme: Theme) -> some View {
        Text(title)
            .font(.system(size: 14))
            .foregroundStyle(theme.secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 26)
            .padding(.bottom, 8)
            .padding(.leading, 16)
    }

    private func note(_ text: String, _ theme: Theme, centred: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundStyle(theme.secondaryText)
            .multilineTextAlignment(centred ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: centred ? .center : .leading)
            .padding(.horizontal, 16)
            .padding(.top, 8)
    }

    private func card(_ theme: Theme, @ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
    }

    private func row(_ label: String, _ value: String, _ theme: Theme) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(theme.text)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .foregroundStyle(theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .font(.system(size: 17))
        .padding(.horizontal, 16)
        .frame(height: 52)
    }
}
