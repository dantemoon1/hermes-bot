import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// An ask from outside a chat (a list's row menu, search) to show a bot's or a regular
/// chat's details over its chat, and whether to put the caret in its name. The chat's name
/// pill takes it once the chat is on screen. A chat is named by its target's id.
@MainActor @Observable
final class DetailsAsk {
    private(set) var botID: String?
    private(set) var rename = false
    /// Counts asks, so the same bot asked for twice is shown twice.
    private(set) var count = 0
    /// Details cover the chat, which is then not looked at.
    var isShowing = false
    /// The roster's asks from `/model` and `/reasoning` already answered, so a chat further
    /// down the stack that hears of one late does not answer it again.
    var commandsTaken = 0
    /// Counts the times details over a chat were put away for it, as by a notification of its.
    private(set) var closes = 0

    /// Details are open beside the chat, in the wide layout: kept through a fold, whichever
    /// chat is turned to.
    var paneOpen = false {
        didSet { if !paneOpen { paneFor = nil } }
    }
    /// A sheet or an alert of the pane's is up, over the chat beside it.
    var hasSheet = false
    /// Photos, the camera or Files is over the chat, opened from the plus beside its message
    /// box (`AttachPlus`): the chat is not looked at meanwhile.
    var isAttaching = false
    /// A picture or video a chat holds, open full screen in Quick Look over it (`FilePreview`):
    /// a copy written for the preview, let go when it closes. The chat is not looked at
    /// meanwhile.
    var previewing: URL? {
        didSet { if let oldValue, oldValue != previewing { FilePreview.letGo(oldValue) } }
    }

    /// Opens or closes the pane where the person asks for it, sliding.
    func showPane(_ open: Bool) { Wide.slide(0.25) { paneOpen = open } }

    /// What the pane was last opened to do, and for which chat.
    private var paneFor: (id: String, rename: Bool, picking: Bool)?
    private var paneAsks = 0

    /// Opens the pane for a chat, the caret in its name or the model picker up if asked:
    /// afresh then, so a pane already open does it too.
    func openPane(for id: String, rename: Bool = false, picking: Bool = false) {
        if rename || picking {
            paneFor = (id, rename, picking)
            paneAsks += 1
        }
        showPane(true)
    }

    /// The pane for a chat: what it was asked to do, and what it is told apart by.
    func pane(for id: String) -> (id: String, rename: Bool, picking: Bool) {
        guard let paneFor, paneFor.id == id else { return ("\(id)#", false, false) }
        return ("\(id)#\(paneAsks)", paneFor.rename, paneFor.picking)
    }

    /// Another chat is showing: what the pane was asked for this one is done with.
    func turned(to id: String?) {
        if paneFor?.id != id { paneFor = nil }
    }

    func ask(_ id: String, rename: Bool = false) {
        botID = id
        self.rename = rename
        count += 1
        // Covered from the start: the chat is pushed first, and must not be read meanwhile.
        isShowing = true
    }

    /// Puts away details over a chat on a phone.
    func close() { closes += 1 }

    /// Nothing asked and nothing covering, as when the roster is back on screen.
    func reset() {
        botID = nil
        isShowing = false
    }

    /// The ask for this bot, taken so no other pill takes it again: whether to rename.
    func take(for id: String) -> Bool? {
        guard botID == id else { return nil }
        botID = nil
        return rename
    }
}

/// The bot's face and name at the top of its chat, or a regular chat's title. A tap shows
/// its details, as the Mac's name pill opens its pane. A new chat not yet made has none. On
/// a phone the face is large over a small pill with the name (`ChatHeader`); in the wide
/// layout both are in one pill, as on the Mac.
struct BotNamePill: View {
    let roster: RosterModel
    let target: ChatTarget
    let look: AvatarLook?
    /// What the bot is up to, for its face at the top of the chat on a phone.
    var work: FaceWork? = nil
    @Environment(DetailsAsk.self) private var asks
    @State private var showsDetails = false
    /// The details about to show take the caret to the name: answered once, by that showing.
    @State private var renameOnOpen = false
    /// The details about to show open the model picker once the models are read (a bare
    /// `/model`), as the Mac's pane does.
    @State private var pickOnOpen = false
    /// The roster's asks for the model picker as last seen here, so a `/model` is told from a
    /// `/reasoning` when details are asked for.
    @State private var modelAsksSeen: Int
    /// The chat under this pill is the one on screen, not one further down the stack or
    /// covered by its details.
    @State private var onScreen = false
    @Environment(\.isWide) private var isWide
    @Environment(\.glassControls) private var isGlass
    @Environment(\.colorScheme) private var scheme

    init(roster: RosterModel, target: ChatTarget, look: AvatarLook?, work: FaceWork? = nil) {
        self.roster = roster
        self.target = target
        self.look = look
        self.work = work
        _modelAsksSeen = State(initialValue: roster.modelPickAsks)
    }

    /// The bot or the regular chat as the roster holds it now; nil for a new chat.
    private enum Held { case bot(Bot), chat(RegularChat) }

    private var held: Held? {
        switch target.kind {
        case .bot(let bot): roster.bots.first { $0.id == bot.id }.map(Held.bot)
        case .regular(let chat): roster.regularChats.first { $0.id == chat.id }.map(Held.chat)
        case .draft: nil
        }
    }

    var body: some View {
        let theme = Theme(scheme)
        let held = held
        let title: String = switch held {
        case .bot(let bot): bot.title
        case .chat(let chat): roster.rowTitle(for: chat)
        case nil: target.displayTitle
        }
        Button { if isWide { asks.showPane(!asks.paneOpen) } else { showsDetails = true } } label: {
            if isWide {
                HStack(spacing: 8) {
                    if let look { BotAvatar(look, size: 28) }
                    Text(verbatim: title)
                        .font(.system(size: 17, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.leading, look == nil ? 16 : 8)
                .padding(.trailing, 16)
                .frame(height: 44)
                .floating(in: Capsule(), theme: theme, glass: isGlass)
            } else if let look {
                // On a phone the face is large in the middle, busy as its bot is.
                FacedName(title: title) { BotAvatar(look, size: ChatHeader.face, work: work) }
            } else {
                HeaderPill(title: title, theme: theme)
                    .padding(.top, ChatHeader.line - 22)
            }
        }
        .buttonStyle(.plain)
        .allowsHitTesting(held != nil)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint(held == nil ? "" : "Shows details")
        .accessibilityShowsLargeContentViewer { Text(verbatim: title) }
        .navigationDestination(isPresented: $showsDetails) {
            switch held {
            case .bot(let bot):
                BotDetailsScreen(bot: bot, roster: roster, startsRenaming: renameOnOpen, startsPickingModel: pickOnOpen)
            case .chat(let chat):
                ChatDetailsScreen(chat: chat, roster: roster, startsRenaming: renameOnOpen, startsPickingModel: pickOnOpen)
            case nil:
                EmptyView()
            }
        }
        .onChange(of: asks.count, initial: true) { takeAsk() }
        .onChange(of: roster.detailsAsks) { takeCommandAsk() }
        .onChange(of: showsDetails) {
            // Covered from the tap, before details have slid in; the details screen says when
            // they go.
            if showsDetails { asks.isShowing = true } else { (renameOnOpen, pickOnOpen) = (false, false) }
        }
        .onAppear {
            onScreen = true
            // Back on screen with no details asked for: an ask that found no chat ends here.
            if !showsDetails, asks.botID == nil { asks.isShowing = false }
        }
        .onDisappear { onScreen = false }
    }

    /// A bare `/model` or `/reasoning` sent from this chat opens its details, the picker too
    /// for `/model`: only from this very chat, while it is on screen, and once.
    private func takeCommandAsk() {
        let picking = roster.modelPickAsks != modelAsksSeen
        modelAsksSeen = roster.modelPickAsks
        guard onScreen, held != nil, !showsDetails, roster.detailsAskedFrom == target.id,
              asks.commandsTaken < roster.detailsAsks
        else { return }
        asks.commandsTaken = roster.detailsAsks
        if isWide { return asks.openPane(for: target.id, picking: picking) }
        pickOnOpen = picking
        showsDetails = true
    }

    private func takeAsk() {
        guard held != nil, let rename = asks.take(for: target.id) else { return }
        if isWide { return asks.openPane(for: target.id, rename: rename) }
        renameOnOpen = rename
        showsDetails = true
    }
}

/// Everything about a bot beyond its chat, on a screen of its own over the chat:
/// the face, the name and what it is for, then cards.
struct BotDetailsScreen: View {
    let bot: Bot
    let roster: RosterModel
    /// Whether details are on screen is the screen's own to say: the pill under it goes
    /// from the screen as details are pushed, so it cannot.
    @Environment(DetailsAsk.self) private var asks
    /// Asked to rename: the caret goes in the name when the screen opens.
    let startsRenaming: Bool
    /// Asked by a bare `/model`: the picker opens once the models are read.
    let startsPickingModel: Bool
    @State private var name: String
    /// The name as last asked for, so leaving the field and closing the screen ask once.
    @State private var asked: String
    @State private var look: AvatarLook
    /// The face as last asked for and the saves of it on their way, counted so only the
    /// latest choice's answer changes what is shown.
    @State private var lookSaves: ChoiceSaves<AvatarLook>
    /// Saves of the name and of the face still on their way.
    @State private var namesSaving = 0
    /// Counts renames asked for, to tell the latest from an earlier one for the same name.
    @State private var renames = 0
    @State private var isPickingFace = false
    @State private var routines: [Routine]?
    @State private var problem: String?
    /// The models the bot could run on. Nil until read, and when there are none to offer:
    /// the model is then shown as words, as before it could be chosen.
    @State private var models: ModelOptions?
    /// How many model saves of this app's had been made when `models` was asked for.
    @State private var modelSavesAtRead = 0
    /// A model chosen here and not yet known to be refused: on its way, or saved and not
    /// yet read back from the gateway.
    @State private var chosenModel: ModelChoice?
    /// How hard the bot thinks as last read or saved, and as chosen here and on its way.
    @State private var savedReasoning: ReasoningLevel?
    @State private var chosenReasoning: ReasoningLevel?
    /// Saves of the model and of reasoning still on their way.
    @State private var modelsSaving = 0
    @State private var reasoningsSaving = 0
    @State private var isPickingModel = false
    /// The picker is on screen, from asking for it until it has gone: an alert asked for
    /// meanwhile is never shown, so it waits for the picker to go.
    @State private var pickerUp = false
    /// A model to agree to that came while the picker was up, with the choice it answers.
    @State private var pendingConfirm: (asking: Confirming, choice: Int)?
    /// A model Hermes wants the person to agree to before it is saved.
    @State private var confirming: Confirming?
    /// What went wrong saving the model or reasoning, said under the Connection card.
    @State private var settingProblem: String?
    /// Count the choices of model and of reasoning, so only the latest says how it went.
    @State private var modelChoices = 0
    @State private var reasoningChoices = 0
    @FocusState private var isNaming: Bool
    /// The line saying what the bot is for, kept as the name is: as typed, as last asked
    /// for, and how many saves of it are on their way.
    @State private var about: String
    @State private var askedAbout: String
    @State private var aboutsSaving = 0
    @State private var describes = 0
    @FocusState private var isDescribing: Bool
    /// The bot's soul as shown: last read, saved, or on its way. Nil until read, and if it can't be.
    @State private var soul: String?
    /// The soul the gateway is known to hold, which a failed save goes back to.
    @State private var savedSoul: String?
    /// The soul being written, while its editor is open or after a save of it failed.
    @State private var draftSoul: String?
    @State private var isWritingSoul = false
    /// The editor was closed by Cancel or Save, not swiped away.
    @State private var soulClosedByButton = false
    @State private var soulSaves = 0
    @State private var soulNote: String?
    @State private var usage: ChatUsage?
    /// Counts reads of the usage, so only the latest is shown.
    @State private var usageReads = 0
    @State private var isConfirmingDelete = false
    @State private var deleteProblem: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    init(bot: Bot, roster: RosterModel, startsRenaming: Bool = false, startsPickingModel: Bool = false) {
        self.bot = bot
        self.roster = roster
        self.startsRenaming = startsRenaming
        self.startsPickingModel = startsPickingModel
        // Known from the first frame, so the screen never opens on a blank name or the wrong face.
        _name = State(initialValue: bot.title)
        _asked = State(initialValue: bot.title)
        _look = State(initialValue: roster.look(for: bot))
        _lookSaves = State(initialValue: ChoiceSaves(roster.look(for: bot)))
        _about = State(initialValue: bot.description)
        _askedAbout = State(initialValue: bot.description)
    }

    struct Confirming: Equatable {
        let choice: ModelChoice
        let message: String
    }

    var body: some View {
        let theme = Theme(scheme)
        ScrollView {
            VStack(spacing: 0) {
                Button { withAnimation(.easeOut(duration: 0.2)) { isPickingFace.toggle() } } label: {
                    BotAvatar(look, size: 96)
                }
                .buttonStyle(.plain)
                .allowsHitTesting(!roster.cannotEditBots)
                .accessibilityLabel("Change face")
                .accessibilityHidden(roster.cannotEditBots)

                nameCard(theme)
                    .padding(.top, 20)

                if let problem {
                    note(problem, theme, centred: true)
                }

                if isPickingFace {
                    FacePicker(look: $look, isMain: bot.isDefault)
                        .padding(.vertical, 18)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity)
                        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
                        .padding(.top, 14)
                        .transition(.opacity)
                }

                // Left out when there is none and none can be given.
                if let soul, !roster.cannotEditBots || !Self.trimmed(soul).isEmpty || draftSoul != nil {
                    section("Personality", theme)
                    personality(soul, theme)
                    if let soulNote { note(soulNote, theme) }
                }

                section("Suggested", theme)
                card(theme) {
                    Button {
                        // The question goes in the message box, to
                        // send or change. Words already there are the person's and stay.
                        roster.chat(for: bot).suggest("What's a routine and how do I set one up?")
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "clock")
                                .font(.system(size: 16))
                                .foregroundStyle(theme.secondaryText)
                            Text("Create a routine")
                                .foregroundStyle(theme.text)
                            Spacer()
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
                }

                if let routines, !routines.isEmpty {
                    section("Routines", theme)
                    card(theme) {
                        VStack(spacing: 0) {
                            ForEach(Array(routines.enumerated()), id: \.element.id) { index, routine in
                                if index > 0 { theme.hairline.frame(height: 1).padding(.leading, 16) }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: routine.name)
                                        .font(.system(size: 17))
                                        .foregroundStyle(theme.text)
                                        .lineLimit(2)
                                        // Stepped back, while when it would run stays readable.
                                        .opacity(routine.isEnabled ? 1 : 0.55)
                                    Text(Self.when(routine))
                                        .font(.system(size: 14))
                                        .foregroundStyle(theme.secondaryText)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                            }
                        }
                    }
                }

                section("Connection", theme)
                card(theme) {
                    VStack(spacing: 0) {
                        row("Gateway", roster.gatewayName ?? "", theme)
                        if let models, !roster.cannotPickModel {
                            theme.hairline.frame(height: 1).padding(.leading, 16)
                            modelRow(shownModel, theme)
                            if let shown = shownModel, let capabilities = models.capabilities(of: shown), capabilities.reasoning,
                               let reasoning = chosenReasoning ?? savedReasoning, !roster.cannotSetReasoning {
                                theme.hairline.frame(height: 1).padding(.leading, 16)
                                reasoningRow(reasoning, capabilities, theme)
                            }
                        } else if let model = heldBot.model, !model.isEmpty {
                            theme.hairline.frame(height: 1).padding(.leading, 16)
                            row("Model", model, theme)
                        }
                    }
                }
                if let note = modelsSaving + reasoningsSaving > 0 ? "Saving…"
                    : settingProblem ?? (models != nil && !roster.cannotPickModel ? "Saved on \(savedTitle)" : nil) {
                    // That a choice here lasts, and is the bot's; that it is on its way; or why
                    // it didn't stay, even where the control has gone because of it.
                    self.note(note, theme)
                }

                if let usage, usage.contextFraction != nil || usage.tokens != nil {
                    section("Usage", theme)
                    card(theme) { usageRows(usage, theme) }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
            // Being deleted: nothing more about it can be changed.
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
                // Not if another model was chosen since: that one says how it went for itself.
                if waiting.choice == modelChoices { confirming = waiting.asking }
            }
        }) {
            if let models {
                ModelPickerScreen(options: models, current: shownModel) { choice in
                    isPickingModel = false
                    switchModel(to: choice, confirmed: false)
                }
            }
        }
        .sheet(isPresented: $isWritingSoul, onDismiss: {
            // Swiped away with words written: they are kept, as leaving the Mac's pane keeps them.
            if !soulClosedByButton { saveSoul() }
            soulClosedByButton = false
        }) {
            SoulEditor(
                botTitle: savedTitle, kept: Binding(get: { draftSoul ?? "" }, set: { draftSoul = $0 }),
                cancel: {
                    soulClosedByButton = true
                    cancelSoul()
                    isWritingSoul = false
                },
                save: {
                    soulClosedByButton = true
                    saveSoul()
                    isWritingSoul = false
                })
        }
        .alert(
            confirming.map { "Switch \(savedTitle) to \($0.choice.model)?" } ?? "",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { asked in
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("Switch Model") { switchModel(to: asked.choice, confirmed: true) }
        } message: { asked in
            Text([asked.message, "This is saved on \(savedTitle)."]
                .filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
        .confirmsDelete(
            isPresented: $isConfirmingDelete, title: "Delete \(savedTitle)?",
            message: "The bot, its chat, its memory and its routines are removed from the gateway. This can't be undone."
        ) {
            Task { if let why = await roster.delete(bot) { deleteProblem = why } }
        }
        .alert("Couldn't delete \(savedTitle)", isPresented: Binding(get: { deleteProblem != nil }, set: { if !$0 { deleteProblem = nil } })) {
            Button("OK") {}
        } message: {
            Text(deleteProblem ?? "")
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
            // One just written, as by the screen this pane takes the place of, is read once
            // it is saved: the old words shown instead could be written back over it.
            await roster.personalitySettled(for: bot)
            if let read = await roster.personality(of: bot) {
                // Read as the gateway holds it, unless something was written meanwhile.
                if soul == nil { (soul, savedSoul) = (read.soul, read.soul) }
                // A soul whose save failed after its screen had gone is offered back to write.
                if draftSoul == nil, !roster.cannotEditBots, let unsaved = roster.unsavedSouls[bot.id] {
                    draftSoul = unsaved
                    soulNote = "This wasn't saved."
                }
                if describes == 0, !isDescribing, about == askedAbout, about == bot.description {
                    (about, askedAbout) = (read.description, read.description)
                }
            }
        }
        .task { routines = await roster.routines(of: bot) }
        .task {
            // Beside the routines, not after them: either can be slow.
            async let models = roster.modelsRead(for: bot)
            async let reasoning = roster.reasoning(of: bot)
            let (read, level) = await (models, reasoning)
            (self.models, self.modelSavesAtRead, self.savedReasoning) = (read?.options, read?.savesBefore ?? 0, level)
            if startsPickingModel, self.models != nil, !roster.cannotPickModel, !isGoing {
                // Once the screen has slid in, as the Mac's pane waits.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, !roster.cannotPickModel, !isGoing, !Wide.paletteIsOpen else { return }
                isPickingModel = true
            }
        }
        // Saved from the message box (`/reasoning high`) while this screen is open.
        .onChange(of: roster.reasoningSaved[bot.id]) { _, saved in
            if let saved, reasoningsSaving == 0 { savedReasoning = saved }
        }
        .task { readUsage() }
        .onChange(of: roster.isWorking(bot)) {
            // A turn of this app's has ended: the chat holds more now.
            if !roster.isWorking(bot) { readUsage() }
        }
        .onChange(of: heldBot.chat?.lastActive) {
            // The chat moved on, from here or anywhere else.
            readUsage()
        }
        .onChange(of: roster.cannotEditBots) {
            // Found out by trying: the picker and the caret go, the note stays.
            isPickingFace = false
            isNaming = false
            isDescribing = false
            isWritingSoul = false
            draftSoul = nil
        }
        .onChange(of: isDescribing) {
            if !isDescribing { describe() }
        }
        .onChange(of: isNaming) {
            // Leaving the field keeps the new name; an empty one goes back to what it was.
            if !isNaming { rename() }
        }
        // So does going back with a name half typed, and the screen going with the editor
        // open. Words offered back after a failed save are not sent again by leaving: they
        // wait, kept by the roster, for the person to save or cancel them.
        // The chat under details is not being looked at.
        .onAppear { asks.isShowing = true }
        .onChange(of: isOver) { asks.hasSheet = isOver }
        .onDisappear {
            (asks.isShowing, asks.hasSheet) = (false, false)
            rename()
            describe()
            if isWritingSoul { saveSoul() }
            pendingConfirm = nil
        }
        .onChange(of: heldBot.description) { old, new in
            // Changed from somewhere else, with nothing of this screen's typed or on its way.
            if aboutsSaving == 0, about == old, askedAbout == old { (about, askedAbout) = (new, new) }
        }
        .onChange(of: heldBot.title) { old, new in
            // Renamed from somewhere else while this is open, with nothing typed or on its way.
            if namesSaving == 0, name == old, asked == old { (name, asked) = (new, new) }
        }
        .onChange(of: roster.look(for: heldBot)) { old, new in
            // The same for the face, as when a save begun before this screen opened lands.
            if let shown = lookSaves.heard(old, new, shown: look) { look = shown }
        }
        .onChange(of: look) {
            let chosen = look
            guard let this = lookSaves.choose(chosen) else { return }
            Task {
                let trouble = await roster.update(bot, look: chosen)
                // A newer choice is not put back because an older one failed, even when it
                // is the same face again; a refusal of the latest shows what the gateway holds.
                guard let shown = lookSaves.settle(this, kept: trouble == nil, held: roster.look(for: heldBot)) else { return }
                problem = trouble
                look = shown
            }
        }
    }

    /// The bot as the roster holds it now, which follows changes made elsewhere.
    private var heldBot: Bot { roster.bots.first { $0.id == bot.id } ?? bot }

    private var isGoing: Bool { roster.deleting.contains(bot.id) }
    /// A sheet or an alert of these details' is up.
    private var isOver: Bool {
        isPickingModel || pickerUp || isWritingSoul || confirming != nil || isConfirmingDelete || deleteProblem != nil
    }

    /// Back, and the bot's menu where it has something in it.
    private func bar(_ theme: Theme) -> some View {
        GlassEffectContainer { HStack {
            DetailsBack {
                // Now, so that a pane opened in this screen's place knows of it.
                if isWritingSoul { saveSoul() }
                dismiss()
            }
            Spacer()
            // The main bot is never deleted.
            let canDelete = !bot.isDefault && !roster.cannotDeleteBots
            if canDelete {
                Menu {
                    Button(role: .destructive) { isConfirmingDelete = true } label: {
                        Label { Text("Delete Bot") } icon: { Image.destructive("trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 44, height: 44)
                        .floating(in: Circle(), theme: theme, glass: true, interactive: !isGoing)
                }
                .accessibilityLabel("More")
                .disabled(isGoing)
            }
            DetailsClose()
        } }
        .environment(\.glassControls, true)
        .padding(.horizontal, 16)
        .clearOfWindowButtons()
        .padding(.top, 6)
        .padding(.bottom, 14)
    }

    /// The name, and under it what the bot is for, in one card.
    private func nameCard(_ theme: Theme) -> some View {
        VStack(spacing: 0) {
            TextField("Name", text: $name)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(theme.text)
                .multilineTextAlignment(.center)
                .submitLabel(.done)
                .focused($isNaming)
                .onSubmit { isNaming = false }
                .padding(.horizontal, 16)
                .frame(height: 52)
                // Still there to read, but not to type over.
                .disabled(roster.cannotEditBots)
                .accessibilityLabel("Bot name")
            // Left out when there is none and none can be given.
            if !roster.cannotEditBots || !about.isEmpty {
                theme.hairline.frame(height: 1).padding(.horizontal, 16)
                TextField("Add a description", text: $about)
                    .font(.system(size: 16))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .submitLabel(.done)
                    .focused($isDescribing)
                    .onSubmit { isDescribing = false }
                    .padding(.horizontal, 16)
                    .frame(height: 48)
                    .disabled(roster.cannotEditBots)
                    .accessibilityLabel("Bot description")
            }
        }
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
    }

    private var savedModel: ModelChoice? {
        Self.savedModel(held: heldBot, models: models, readIsNewest: roster.modelSaves(of: bot) == modelSavesAtRead)
    }

    /// The model the bot runs on as the gateway last said. The list of models was read when
    /// the screen opened, and what it names as the bot's wins over the roster, which may not
    /// have been read since the bot was changed elsewhere; unless this app has saved a model
    /// since that read (`readIsNewest` false), which the roster then holds.
    static func savedModel(held: Bot, models: ModelOptions?, readIsNewest: Bool) -> ModelChoice? {
        if readIsNewest, let current = models?.current { return current }
        if let model = held.model, !model.isEmpty, let provider = held.provider, !provider.isEmpty {
            let choice = ModelChoice(provider: provider, model: model)
            return models?.listed(choice) ?? choice
        }
        // A read made before this app's own save is not the bot's word any longer.
        return readIsNewest ? models?.current : nil
    }

    /// The model the row shows: as chosen here, or else as saved.
    private var shownModel: ModelChoice? { chosenModel ?? savedModel }

    private func modelRow(_ shown: ModelChoice?, _ theme: Theme) -> some View {
        // A bot whose settings name no provider can still be given a model.
        let value = shown?.model ?? (heldBot.model.flatMap { $0.isEmpty ? nil : $0 } ?? "Choose")
        return Button { isPickingModel = true } label: {
            HStack(spacing: 12) {
                Text("Model")
                    .foregroundStyle(theme.text)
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
                Text("Reasoning")
                    .foregroundStyle(theme.text)
                Spacer(minLength: 8)
                Text(level.title)
                    .foregroundStyle(theme.secondaryText)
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

    /// Saves the model chosen, showing it at once and going back if it isn't saved.
    private func switchModel(to choice: ModelChoice, confirmed: Bool) {
        guard confirmed || choice != shownModel else { return }
        chosenModel = choice
        settingProblem = nil
        modelChoices += 1
        modelsSaving += 1
        let this = modelChoices
        Task {
            let outcome = await roster.setModel(choice, for: bot, confirmed: confirmed)
            modelsSaving -= 1
            // A later choice says how it went for itself. What an earlier one saved shows
            // through the roster, which is read again after every save.
            guard modelChoices == this else { return }
            switch outcome {
            case .saved:
                // Shown from the roster once it has it, so a change made elsewhere later shows too.
                if savedModel == choice { chosenModel = nil }
            case .needsConfirming(let said):
                chosenModel = nil
                let asking = Confirming(choice: choice, message: said)
                if pickerUp { pendingConfirm = (asking, this) } else { confirming = asking }
            case .failed(let trouble):
                chosenModel = nil
                settingProblem = trouble
            }
        }
    }

    /// Saves how hard the bot thinks, showing it at once and going back if it isn't saved.
    private func think(_ level: ReasoningLevel) {
        guard level != (chosenReasoning ?? savedReasoning) else { return }
        chosenReasoning = level
        settingProblem = nil
        reasoningChoices += 1
        reasoningsSaving += 1
        let this = reasoningChoices
        Task {
            let trouble = await roster.setReasoning(level, for: bot)
            reasoningsSaving -= 1
            // Saves go one at a time and in order, so the last one saved is the bot's.
            if trouble == nil { savedReasoning = level }
            guard reasoningChoices == this else { return }
            chosenReasoning = nil
            settingProblem = trouble
        }
    }

    /// The bot's name as the roster has it now, which is the last one known to be saved.
    private var savedTitle: String { heldBot.title }

    private func rename() {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, wanted != asked, !isGoing, !roster.cannotEditBots else {
            name = asked
            return
        }
        (name, asked) = (wanted, wanted)
        namesSaving += 1
        renames += 1
        let this = renames
        Task {
            let trouble = await roster.update(bot, title: wanted)
            namesSaving -= 1
            // Only while this is still the latest rename asked for.
            guard renames == this else { return }
            problem = trouble
            if trouble != nil {
                // Back to the name that is saved, leaving alone anything typed since.
                asked = savedTitle
                if name == wanted { name = asked }
            }
        }
    }

    /// The line saying what the bot is for, saved as the name is. An empty one is allowed.
    private func describe() {
        let wanted = about.trimmingCharacters(in: .whitespacesAndNewlines)
        guard wanted != askedAbout, !isGoing, !roster.cannotEditBots else {
            about = askedAbout
            return
        }
        (about, askedAbout) = (wanted, wanted)
        aboutsSaving += 1
        describes += 1
        let this = describes
        Task {
            let outcome = await roster.update(bot, description: wanted).value
            aboutsSaving -= 1
            guard describes == this else { return }
            problem = outcome.said
            if !outcome.saved {
                askedAbout = heldBot.description
                if about == wanted { about = askedAbout }
            }
        }
    }

    /// Saves the soul being written, if it changed. Asked for by Save, by swiping the editor
    /// away and by going back, so words written are never dropped by leaving.
    private func saveSoul() {
        guard let draft = draftSoul else { return }
        draftSoul = nil
        guard let shown = soul, Self.trimmed(draft) != Self.trimmed(shown), !isGoing, !roster.cannotEditBots else {
            // Left as it is: nothing is left unsaved.
            if let shown = soul, Self.trimmed(draft) == Self.trimmed(shown) {
                roster.discardUnsavedSoul(for: bot)
                soulNote = nil
            }
            return
        }
        soul = draft
        soulNote = nil
        soulSaves += 1
        let this = soulSaves
        // Taken in hand now, before the screen can go, so the next message waits for it.
        let save = roster.update(bot, soul: draft)
        Task {
            let outcome = await save.value
            if outcome.saved { savedSoul = draft }
            guard soulSaves == this else { return }
            soulNote = outcome.said
            if !outcome.saved {
                // Back to what the gateway holds, with the words kept to write again or copy.
                soul = savedSoul
                if draftSoul == nil, !roster.cannotEditBots { draftSoul = draft }
            }
        }
    }

    /// Lets go of the soul being written, and of one offered back after failing to save.
    private func cancelSoul() {
        draftSoul = nil
        soulNote = nil
        roster.discardUnsavedSoul(for: bot)
    }

    /// The soul: four lines at rest, opened in an editor of its own with Cancel and Save, so
    /// paragraphs are not changed by a stray tap.
    private func personality(_ soul: String, _ theme: Theme) -> some View {
        // Words that did not save are what is shown and written on from.
        let shown = Self.trimmed(draftSoul ?? soul)
        return Button {
            if draftSoul == nil { draftSoul = soul }
            soulNote = nil
            isWritingSoul = true
        } label: {
            HStack(spacing: 12) {
                Text(verbatim: shown.isEmpty ? "Say how this bot should talk" : shown)
                    .foregroundStyle(shown.isEmpty ? theme.secondaryText : theme.text)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !roster.cannotEditBots {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                }
            }
            .font(.system(size: 16))
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(DetailsRowStyle())
        // Still there to read, but not to change.
        .allowsHitTesting(!roster.cannotEditBots)
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
        .accessibilityLabel("Personality")
        .accessibilityValue(shown)
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Reads the chat's usage. The latest read is the one shown, and one that finds the
    /// chat can no longer say clears the card.
    private func readUsage() {
        usageReads += 1
        let this = usageReads
        Task {
            let read = await roster.usage(of: bot)
            if usageReads == this { usage = read }
        }
    }

    /// How full the chat is, and what the bot has used.
    @ViewBuilder
    private func usageRows(_ usage: ChatUsage, _ theme: Theme) -> some View {
        VStack(spacing: 0) {
            if let fraction = usage.contextFraction, let used = usage.contextUsed, let max = usage.contextMax {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        Text("Context")
                            .foregroundStyle(theme.text)
                        Spacer(minLength: 8)
                        Text("\(Self.count(used)) / \(Self.count(max)) · \(Int((fraction * 100).rounded()))%")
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
                row("Tokens used", Self.count(tokens), theme)
                    .accessibilityHint("Since the bot's chat last started on the gateway")
            }
        }
    }

    /// A count of tokens, shortened: 68K, 1.2M.
    static func count(_ tokens: Int) -> String {
        tokens.formatted(.number.notation(.compactName))
    }

    /// When a routine runs, in words. A paused one still says when it would.
    static func when(_ routine: Routine) -> String {
        let schedule = RoutineSchedule.text(for: routine.schedule)
        if routine.isEnabled { return schedule }
        return schedule.isEmpty ? "Paused" : "Paused · \(schedule)"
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
            // A row's pressed fill keeps to the card's corners.
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
    }

    private func row(_ label: String, _ value: String, _ theme: Theme) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .foregroundStyle(theme.text)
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

/// A row in a details card darkens a little while it is pressed.
struct DetailsRowStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Theme(scheme).hover.opacity(configuration.isPressed ? 1 : 0))
    }
}

/// Writing a bot's personality, with Cancel and Save.
private struct SoulEditor: View {
    let botTitle: String
    /// The words kept by the details, so a swipe away keeps them too.
    @Binding var kept: String
    let cancel: () -> Void
    let save: () -> Void
    /// Shown from a copy of its own, so the words stay in sight as the sheet goes.
    @State private var text = ""
    @FocusState private var isWriting: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        NavigationStack {
            TextEditor(text: $text)
                .font(.system(size: 17))
                .foregroundStyle(theme.text)
                .scrollContentBackground(.hidden)
                .focused($isWriting)
                .padding(.horizontal, 12)
                .background(theme.canvas)
                .navigationTitle("Personality")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    // Escape is Cancel, never the sheet going away, which saves.
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel).keyboardShortcut(.cancelAction) }
                    ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
                }
                .accessibilityLabel("Personality of \(botTitle)")
        }
        .onAppear {
            text = kept
            isWriting = true
        }
        .onChange(of: text) { kept = text }
    }
}
