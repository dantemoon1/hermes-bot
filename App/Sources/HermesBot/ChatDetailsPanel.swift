import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Right-hand details pane for a regular chat: editable title, Connection card (Gateway,
/// per-chat Model & Reasoning), Usage card, and Chat actions (Branch, Archive, Delete).
struct ChatDetailsPanel: View {
    let chat: RegularChat
    let roster: RosterModel
    let renameAsks: Int
    @Binding var renamesAnswered: Int
    let modelAsks: Int
    @Binding var modelAsksAnswered: Int
    let requestDelete: (RegularChat) -> Void
    let close: () -> Void
    var report: (_ what: String, _ why: String) -> Void = { _, _ in }

    @State private var title: String
    @State private var asked: String
    @State private var isOverTitle = false
    @FocusState private var isEditingTitle: Bool
    @State private var problem: String?
    @State private var renames = 0
    @State private var titlesSaving = 0

    @State private var models: ModelOptions?
    @State private var modelsReadBefore = 0
    @State private var modelsAsked = false
    @State private var picksWhenRead = false
    @State private var chosenModel: ModelChoice?
    @State private var savedReasoning: ReasoningLevel?
    @State private var chosenReasoning: ReasoningLevel?
    @State private var modelsSaving = 0
    @State private var reasoningsSaving = 0
    @State private var modelChoices = 0
    @State private var reasoningChoices = 0
    @State private var settingProblem: String?
    @State private var isPickingModel = false
    @State private var confirming: Confirming?

    @State private var usage: ChatUsage?
    @State private var usageReads = 0
    @State private var isBranching = false

    @Environment(\.colorScheme) private var scheme

    private struct Confirming {
        let choice: ModelChoice
        let message: String
        let token: String?
    }

    init(
        chat: RegularChat,
        roster: RosterModel,
        renameAsks: Int,
        renamesAnswered: Binding<Int>,
        modelAsks: Int,
        modelAsksAnswered: Binding<Int>,
        requestDelete: @escaping (RegularChat) -> Void,
        close: @escaping () -> Void,
        report: @escaping (_ what: String, _ why: String) -> Void = { _, _ in }
    ) {
        self.chat = chat
        self.roster = roster
        self.renameAsks = renameAsks
        _renamesAnswered = renamesAnswered
        self.modelAsks = modelAsks
        _modelAsksAnswered = modelAsksAnswered
        self.requestDelete = requestDelete
        self.close = close
        self.report = report
        let initial = roster.rowTitle(for: chat)
        _title = State(initialValue: initial)
        _asked = State(initialValue: initial)
    }

    private var savedTitle: String {
        let current = roster.regularChats.first { $0.id == chat.id } ?? chat
        return roster.rowTitle(for: current)
    }

    private var currentModelName: String? {
        let current = roster.regularChats.first { $0.id == chat.id } ?? chat
        return current.model
    }

    private var savedModel: ModelChoice? {
        let target = ChatTarget(chat)
        let readIsNewest = models != nil && roster.modelSaves(of: target) == modelsReadBefore
        if let modelName = currentModelName, !modelName.isEmpty, let models {
            // Two providers may offer one model: the chat's own is the one saved from here,
            // else the one the gateway stores for it, and only then the first that has it.
            let current = roster.regularChats.first { $0.id == chat.id } ?? chat
            let having = models.providers.filter { $0.models.contains(modelName) }
            if let saved = roster.regularState.modelSaved[chat.id], saved.model == modelName,
               let provider = having.first(where: { $0.isCalled(saved.provider) }) {
                return ModelChoice(provider: provider.slug, model: modelName)
            }
            if let stored = current.provider, let provider = having.first(where: { $0.isCalled(stored) }) {
                return ModelChoice(provider: provider.slug, model: modelName)
            }
            if let provider = having.first {
                return ModelChoice(provider: provider.slug, model: modelName)
            }
        }
        return readIsNewest ? models?.current : nil
    }

    private var shownModel: ModelChoice? {
        chosenModel ?? savedModel
    }

    private var isGoing: Bool {
        roster.regularState.deletingIDs.contains(chat.id)
    }

    private var target: ChatTarget {
        ChatTarget(roster.regularChats.first { $0.id == chat.id } ?? chat)
    }

    private var subtitleText: String? {
        guard let date = chat.startedAt ?? chat.lastActive else { return nil }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    var body: some View {
        let theme = Theme(scheme)
        ScrollView {
            VStack(spacing: 0) {
                VStack(spacing: 2) {
                    TextField("Chat title", text: $title)
                        .textFieldStyle(.plain)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(theme.text)
                        .multilineTextAlignment(.center)
                        .focused($isEditingTitle)
                        .onSubmit { isEditingTitle = false }
                        .onExitCommand {
                            title = asked
                            isEditingTitle = false
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        // A subtle pill cues that the title can be typed over, matching DetailsPanel.
                        .background(theme.bubble.opacity(isOverTitle || isEditingTitle ? 1 : 0), in: RoundedRectangle(cornerRadius: 8))
                        .onHover { isOverTitle = $0 && !roster.regularState.cannotMutate && !isGoing }
                        .allowsHitTesting(!roster.regularState.cannotMutate && !isGoing)
                        .padding(.horizontal, 6)
                        .accessibilityLabel("Chat title")
                    if let subtitleText {
                        Text(subtitleText)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                }

                if let problem {
                    Text(problem)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }

                section("Connection", theme)
                card(theme) {
                    VStack(spacing: 0) {
                        row("Gateway", roster.gatewayName ?? "", theme)
                        if let models, !roster.regularState.cannotPickModel {
                            theme.hairline.frame(height: 1).padding(.leading, 14)
                            modelRow(shownModel, models, theme)
                            if let shown = shownModel,
                               let capabilities = models.capabilities(of: shown),
                               capabilities.reasoning,
                               let reasoning = chosenReasoning ?? savedReasoning,
                               !roster.regularState.cannotSetReasoning {
                                theme.hairline.frame(height: 1).padding(.leading, 14)
                                reasoningRow(reasoning, capabilities, theme)
                            }
                        } else if let model = currentModelName, !model.isEmpty {
                            theme.hairline.frame(height: 1).padding(.leading, 14)
                            row("Model", model, theme)
                        }
                    }
                }
                if let note = modelsSaving + reasoningsSaving > 0 ? "Saving…"
                    : settingProblem ?? (models != nil && !roster.regularState.cannotPickModel ? "For this chat" : nil) {
                    Text(note)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .padding(.top, 8)
                }

                if let usage, usage.contextFraction != nil || usage.tokens != nil {
                    section("Usage", theme)
                    card(theme) { usageRows(usage, theme) }
                }

                if !roster.regularState.cannotBranch || !roster.regularState.cannotMutate {
                    section("Chat", theme)
                    card(theme) {
                        VStack(spacing: 0) {
                            if !roster.regularState.cannotBranch {
                                actionRow("Branch chat", symbol: "arrow.triangle.branch", disabled: isBranching, theme) {
                                    branch()
                                }
                            }
                            if !roster.regularState.cannotMutate {
                                if !roster.regularState.cannotBranch {
                                    theme.hairline.frame(height: 1).padding(.leading, 14)
                                }
                                actionRow("Archive chat", symbol: "archivebox", disabled: false, theme) {
                                    archive()
                                }
                                theme.hairline.frame(height: 1).padding(.leading, 14)
                                actionRow("Delete chat", symbol: "trash", disabled: false, isDestructive: true, theme) {
                                    requestDelete(chat)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 13)
            .padding(.top, 60)
            .padding(.bottom, 20)
            .opacity(isGoing ? 0.4 : 1)
            .disabled(isGoing)
        }
        .overlay(alignment: .topTrailing) {
            WhenHovered { isHovered in
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.text)
                        .frame(width: 34, height: 34)
                        .background(isHovered ? theme.controlHover : theme.control, in: Circle())
                        .overlay(Circle().strokeBorder(theme.hairline))
                        .shadow(color: theme.floatShadow, radius: 6, y: 2)
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close details")
            .help("Close")
            .padding(.top, 13)
            .padding(.trailing, 13)
        }
        .frame(width: DetailsPanel.width)
        .background(theme.canvas)
        .onAppear {
            if renameAsks > renamesAnswered { startRenaming() }
        }
        .onChange(of: renameAsks) {
            if renameAsks > renamesAnswered { startRenaming() }
        }
        .onChange(of: isEditingTitle) { wasFocused, nowFocused in
            if wasFocused, !nowFocused {
                rename()
            }
        }
        .onChange(of: savedTitle) { _, updated in
            if !isEditingTitle, titlesSaving == 0 {
                title = updated
                asked = updated
            }
        }
        .task(id: chat.id) {
            takeModelAsk()
            let t = target
            async let readModels = roster.modelsRead(for: t)
            async let readReasoning = roster.reasoning(of: t)
            let (read, level) = await (readModels, readReasoning)
            if let read {
                models = read.options
                modelsReadBefore = read.savesBefore
            }
            savedReasoning = level
            modelsAsked = true
            readUsage()
            if picksWhenRead { openModelPicker() }
        }
        .onChange(of: modelAsks) {
            takeModelAsk()
            if modelsAsked, picksWhenRead { openModelPicker() }
        }
        .onChange(of: roster.regularState.reasoningSaved[target.key]) { _, saved in
            if let saved, reasoningsSaving == 0 { savedReasoning = saved }
        }
        .onChange(of: roster.isWorking(target)) { _, working in
            if !working { readUsage() }
        }
        .onChange(of: roster.regularChats.first { $0.id == chat.id }?.lastActive) {
            readUsage()
        }
        .onDisappear {
            rename()
        }
        .alert(
            confirming.map { "Switch to \($0.choice.model)?" } ?? "",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { asked in
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("Switch Model") {
                switchModel(to: asked.choice, confirmed: true, confirmToken: asked.token)
            }
        } message: { asked in
            Text([asked.message, "For this chat."].filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
    }

    private func modelRow(_ shown: ModelChoice?, _ models: ModelOptions, _ theme: Theme) -> some View {
        let value = shown?.model ?? (currentModelName.flatMap { $0.isEmpty ? nil : $0 } ?? "Choose")
        return WhenHovered { isHovered in
            Button { isPickingModel.toggle() } label: {
                HStack(spacing: 12) {
                    Text("Model")
                        .foregroundStyle(theme.text)
                    Spacer(minLength: 8)
                    HStack(spacing: 5) {
                        Text(value)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(theme.secondaryText)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(theme.hover.opacity(isHovered || isPickingModel ? 1 : 0))
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model")
        .accessibilityValue(value)
        .help("Choose the model for this chat")
        .popover(isPresented: $isPickingModel, arrowEdge: .leading) {
            ModelPicker(options: models, current: shown) { choice in
                isPickingModel = false
                switchModel(to: choice, confirmed: false, confirmToken: nil)
            }
        }
    }

    private func reasoningRow(_ level: ReasoningLevel, _ capabilities: ModelCapabilities, _ theme: Theme) -> some View {
        WhenHovered { isHovered in
            Menu {
                ForEach(ReasoningLevel.choices(for: capabilities, keeping: level), id: \.self) { choice in
                    Toggle(choice.title, isOn: Binding(get: { choice == level }, set: { if $0 { think(choice) } }))
                }
            } label: {
                HStack(spacing: 12) {
                    Text("Reasoning")
                        .foregroundStyle(theme.text)
                    Spacer(minLength: 8)
                    HStack(spacing: 5) {
                        Text(level.title)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(theme.secondaryText)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(theme.hover.opacity(isHovered && modelsSaving == 0 ? 1 : 0))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .disabled(modelsSaving > 0)
            .accessibilityLabel("Reasoning")
            .accessibilityValue(level.title)
            .help("How hard Hermes thinks in this chat")
        }
    }

    private func switchModel(to choice: ModelChoice, confirmed: Bool, confirmToken: String?) {
        guard confirmed || choice != shownModel else { return }
        chosenModel = choice
        settingProblem = nil
        modelChoices += 1
        modelsSaving += 1
        let this = modelChoices
        let t = target
        Task {
            let outcome = await roster.setModel(choice, for: t, confirmed: confirmed, confirmToken: confirmToken)
            modelsSaving -= 1
            guard modelChoices == this else { return }
            switch outcome {
            case .saved:
                if savedModel == choice { chosenModel = nil }
            case .needsConfirming(let said, let token):
                chosenModel = nil
                try? await Task.sleep(for: .milliseconds(400))
                guard modelChoices == this else { return }
                confirming = Confirming(choice: choice, message: said, token: token)
            case .failed(let trouble):
                chosenModel = nil
                settingProblem = trouble
            }
        }
    }

    private func think(_ level: ReasoningLevel) {
        guard level != (chosenReasoning ?? savedReasoning) else { return }
        chosenReasoning = level
        settingProblem = nil
        reasoningChoices += 1
        reasoningsSaving += 1
        let this = reasoningChoices
        let t = target
        Task {
            let trouble = await roster.setReasoning(level, for: t)
            reasoningsSaving -= 1
            if trouble == nil { savedReasoning = level }
            guard reasoningChoices == this else { return }
            chosenReasoning = nil
            settingProblem = trouble
        }
    }

    private func takeModelAsk() {
        guard modelAsks != modelAsksAnswered else { return }
        modelAsksAnswered = modelAsks
        picksWhenRead = true
    }

    private func openModelPicker() {
        picksWhenRead = false
        guard models != nil, !roster.regularState.cannotPickModel, !isGoing else { return }
        Task {
            // Once the pane has slid in; a popover asked for sooner is not shown.
            try? await Task.sleep(for: .milliseconds(300))
            // Not over a chat whose delete began, or a gateway that refused, meanwhile.
            guard !Task.isCancelled, models != nil, !roster.regularState.cannotPickModel, !isGoing else { return }
            isPickingModel = true
        }
    }

    private func startRenaming() {
        renamesAnswered = renameAsks
        Task {
            // Once the pane has slid in; sooner and the field does not take the caret.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            isEditingTitle = true
        }
    }

    private func rename() {
        let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, wanted != asked, !isGoing, !roster.regularState.cannotMutate else {
            title = asked
            return
        }
        (title, asked) = (wanted, wanted)
        titlesSaving += 1
        renames += 1
        let this = renames
        Task {
            let trouble = await roster.renameRegularChat(chat, to: wanted)
            titlesSaving -= 1
            guard renames == this else { return }
            problem = trouble
            if trouble != nil {
                asked = savedTitle
                if title == wanted { title = asked }
            }
        }
    }

    private func branch() {
        guard !isBranching else { return }
        isBranching = true
        Task {
            let trouble = await roster.branchRegularChat(chat)
            isBranching = false
            if let trouble { report("Couldn't branch \(asked)", trouble) }
        }
    }

    private func archive() {
        Task {
            if let trouble = await roster.archiveRegularChat(chat) {
                report("Couldn't archive \(asked)", trouble)
            } else {
                close()
            }
        }
    }

    private func readUsage() {
        usageReads += 1
        let this = usageReads
        let t = target
        Task {
            let read = await roster.usage(of: t)
            if usageReads == this { usage = read }
        }
    }

    @ViewBuilder
    private func usageRows(_ usage: ChatUsage, _ theme: Theme) -> some View {
        VStack(spacing: 0) {
            if let fraction = usage.contextFraction, let used = usage.contextUsed, let max = usage.contextMax {
                VStack(spacing: 8) {
                    HStack(spacing: 12) {
                        Text("Context")
                            .foregroundStyle(theme.text)
                        Spacer(minLength: 8)
                        Text("\(DetailsPanel.count(used)) / \(DetailsPanel.count(max)) · \(Int((fraction * 100).rounded()))%")
                            .foregroundStyle(theme.secondaryText)
                            .monospacedDigit()
                    }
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
                .font(.system(size: 13))
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Context")
                .accessibilityValue("\(Int((fraction * 100).rounded())) percent full")
            }
            if let tokens = usage.tokens {
                if usage.contextFraction != nil { theme.hairline.frame(height: 1).padding(.leading, 14) }
                row("Tokens used", DetailsPanel.count(tokens), theme)
                    .help("Since this chat last started on the gateway")
            }
        }
    }

    private func actionRow(_ label: String, symbol: String, disabled: Bool, isDestructive: Bool = false, _ theme: Theme, action: @escaping () -> Void) -> some View {
        WhenHovered { isHovered in
            Button(action: action) {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.system(size: 12.5))
                        .foregroundStyle(isDestructive ? .red : theme.secondaryText)
                        .frame(width: 16)
                    Text(label)
                        .foregroundStyle(isDestructive ? .red : theme.text)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(theme.hover.opacity(isHovered && !disabled ? 1 : 0))
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    private func section(_ title: String, _ theme: Theme) -> some View {
        Text(title)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 22)
            .padding(.bottom, 8)
            .padding(.leading, 6)
    }

    private func card(_ theme: Theme, @ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
    }

    private func row(_ label: String, _ value: String, _ theme: Theme) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .foregroundStyle(theme.text)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 14)
        .frame(height: 40)
    }
}
