import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// A group's details, over its chat: its faces and name, its bots with their handles, who
/// answers what names no bot, and deleting it.
struct GroupDetailsScreen: View {
    let group: GroupChat
    let roster: RosterModel
    /// Asked to rename: the caret goes in the name when the screen opens.
    let startsRenaming: Bool
    /// A bot chosen here, to open once details have gone.
    let goTo: (Bot.ID) -> Void
    @Environment(DetailsAsk.self) private var asks
    @State private var name: String
    /// The name as last asked for, so leaving the field and closing the screen ask once.
    @State private var asked: String
    @State private var problem: String?
    @State private var accessGuide: ShareRecipient?
    @State private var isConfirmingDelete = false
    @State private var trouble: (what: String, why: String)?
    @FocusState private var isNaming: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closePane) private var closePane

    init(group: GroupChat, roster: RosterModel, startsRenaming: Bool = false, goTo: @escaping (Bot.ID) -> Void) {
        self.group = group
        self.roster = roster
        self.startsRenaming = startsRenaming
        self.goTo = goTo
        _name = State(initialValue: group.name)
        _asked = State(initialValue: group.name)
    }

    /// The group as the gateway now lists it, which follows a rename made elsewhere.
    private var held: GroupChat { roster.listedGroup(group.id) ?? group }
    private var isGoing: Bool { roster.isDeleting(group) }
    private var room: GroupRoom { roster.room(for: group) }
    /// An alert of these details' is up.
    private var isOver: Bool { accessGuide != nil || isConfirmingDelete || trouble != nil }

    /// Who answers, as the gateway last said, or as just chosen while that is being saved.
    private var routing: GroupRouting? { room.leadBeingSaved ?? room.status.settings?.routing }

    var body: some View {
        let theme = Theme(scheme)
        let held = held
        let routing = routing
        ScrollView {
            VStack(spacing: 0) {
                GroupFaces(looks: held.members.compactMap { roster.look(ofMember: $0.id, in: held) }, size: 72, ground: theme.canvas)

                TextField("Group name", text: $name)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .multilineTextAlignment(.center)
                    .submitLabel(.done)
                    .focused($isNaming)
                    .onSubmit { isNaming = false }
                    .padding(.horizontal, 16)
                    .frame(height: 52)
                    .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
                    .padding(.top, 20)
                    .accessibilityLabel("Group name")
                Text("\(held.members.count) bots")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 8)
                if let problem { note(problem, theme, centred: true) }

                section("Bots", theme)
                card(theme) {
                    VStack(spacing: 0) {
                        ForEach(Array(held.members.enumerated()), id: \.element.id) { index, seat in
                            if index > 0 { theme.hairline.frame(height: 1).padding(.leading, 56) }
                            seatRow(seat, isLead: routing == .lead(memberID: seat.id), theme)
                        }
                    }
                }
                note("Write @ and a bot's handle to ask only that bot.", theme)

                if let recipient = ShareBridge.shared.directory?.recipients.first(where: { $0.id == "group:\(group.id)" }) {
                    section("Quick access", theme)
                    card(theme) { QuickAccessRow { accessGuide = recipient } }
                }

                section("Group", theme)
                card(theme) {
                    VStack(spacing: 0) {
                        if let routing, roster.groupState.support?.setsRouting == true {
                            leadRow(routing, in: held, theme)
                            theme.hairline.frame(height: 1).padding(.leading, 16)
                        }
                        Button { isConfirmingDelete = true } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "trash")
                                    .font(.system(size: 17))
                                    .frame(width: 22)
                                Text("Delete Group")
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(Color.red)
                            .font(.system(size: 17))
                            .padding(.horizontal, 16)
                            .frame(height: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(DetailsRowStyle())
                    }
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
        .sheet(item: $accessGuide) { QuickAccessGuide(recipient: $0) }
        .confirmsDelete(
            isPresented: $isConfirmingDelete, title: "Delete “\(ShownText.visible(held.name, oneLine: true))”?",
            message: "The group and everything said in it are removed from the gateway. Its bots are kept. This can't be undone."
        ) {
            let group = held
            // Stays up until the gateway answers, so a refusal is said here; once deleted,
            // the group leaves the list and its screens go with it.
            Task { if let why = await roster.delete(group) { trouble = ("Couldn't delete \(ShownText.visible(group.name, oneLine: true))", why) } }
        }
        .alert(trouble?.what ?? "", isPresented: Binding(get: { trouble != nil }, set: { if !$0 { trouble = nil } })) {
            Button("OK") {}
        } message: {
            Text(trouble?.why ?? "")
        }
        .task {
            guard startsRenaming else { return }
            // Once the screen has slid in; sooner and the field does not take the caret.
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, !Wide.paletteIsOpen else { return }
            isNaming = true
        }
        // Leaving the field keeps the new name; an empty one goes back to what it was. So
        // does going back with a name half typed.
        .onChange(of: isNaming) { if !isNaming { rename() } }
        .onChange(of: held.name) { old, new in
            // Renamed from somewhere else while this is open, with nothing typed here.
            if !isNaming, name == old { (name, asked) = (new, new) }
        }
        // The chat under details is not being looked at.
        .onAppear { asks.isShowing = true }
        .onChange(of: isOver) { asks.hasSheet = isOver }
        .onDisappear {
            (asks.isShowing, asks.hasSheet) = (false, false)
            rename()
        }
    }

    private func bar(_ theme: Theme) -> some View {
        GlassEffectContainer { HStack {
            // Not while a delete is on its way: its refusal is said here.
            DetailsBack { dismiss() }
                .disabled(isGoing)
            Spacer()
            DetailsClose()
                .disabled(isGoing)
        } }
        .environment(\.glassControls, true)
        .padding(.horizontal, 16)
        .clearOfWindowButtons()
        .padding(.top, 6)
        .padding(.bottom, 14)
    }

    /// One of the group's bots: a tap goes to its chat, where it is still on this gateway.
    private func seatRow(_ seat: GroupMember, isLead: Bool, _ theme: Theme) -> some View {
        let bot = roster.bot(in: seat)
        return Button {
            guard let bot else { return }
            goTo(bot.id)
            dismiss()
        } label: {
            HStack(spacing: closePane == nil ? 12 : 8) {
                if let bot {
                    BotAvatar(roster.look(for: bot), size: 28)
                } else {
                    Circle().fill(theme.surface).frame(width: 28, height: 28)
                }
                Text(verbatim: ShownText.visible(roster.name(of: seat), oneLine: true))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .layoutPriority(closePane == nil ? 0 : 1)
                if isLead {
                    Text("· Lead")
                        .foregroundStyle(theme.secondaryText)
                        .padding(.leading, closePane == nil ? 0 : -3)
                        .fixedSize()
                }
                Spacer(minLength: closePane == nil ? 8 : 0)
                Text(verbatim: "@\(ShownText.visible(seat.handle, oneLine: true))")
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                if bot != nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                        .accessibilityHidden(true)
                }
            }
            // Smaller in the pane, which is narrower than a phone.
            .font(.system(size: closePane == nil ? 17 : 15))
            .padding(.horizontal, 16)
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(DetailsRowStyle())
        .disabled(bot == nil)
        .accessibilityHint(bot == nil ? "No longer on this gateway" : "Opens its chat")
    }

    /// Who answers what names no bot: a row with a menu, as a bot's Reasoning is.
    private func leadRow(_ routing: GroupRouting, in group: GroupChat, _ theme: Theme) -> some View {
        let shown: GroupLead = switch routing {
        case .everyone: .everyone
        case .automatic: .automatic
        case .lead(let member): .bot(member)
        }
        let bots = group.members.map { (id: $0.id, name: roster.name(of: $0)) }
        let offersAutomatic = room.status.canPickAutomatically || routing == .automatic
        return LeadRow(lead: shown, bots: bots, offersAutomatic: offersAutomatic, theme: theme) { choose($0) }
            .disabled(room.leadBeingSaved != nil)
    }

    /// Saves who answers, showing it at once and going back if it does not stay.
    private func choose(_ lead: GroupLead) {
        let wanted: GroupRouting = switch lead {
        case .everyone: .everyone
        case .automatic: .automatic
        case .bot(let seat): .lead(memberID: seat)
        }
        guard wanted != routing, room.leadBeingSaved == nil else { return }
        problem = nil
        let group = held
        Task { if let why = await roster.setRouting(wanted, in: group) { problem = why } }
    }

    private func rename() {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else {
            name = held.name
            return
        }
        guard wanted != asked, wanted != held.name, !isGoing else { return }
        asked = wanted
        problem = nil
        let group = held
        Task {
            if let why = await roster.rename(group, to: wanted) {
                problem = "Couldn't rename the group. \(why)"
                if asked == wanted {
                    name = held.name
                    asked = held.name
                }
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
}

/// Who answers what is said in a group without naming a bot: Everyone, Hermes's own pick
/// where it can make one, or one of the group's bots. A row with a menu, labelled "Lead".
struct LeadRow: View {
    let lead: GroupLead
    /// The bots that may lead, by what the choice names them with, and their names.
    let bots: [(id: String, name: String)]
    let offersAutomatic: Bool
    let theme: Theme
    let choose: (GroupLead) -> Void

    private var title: String {
        switch lead {
        case .everyone: "Everyone"
        case .automatic: "Automatic"
        case .bot(let id): bots.first { $0.id == id }.map { ShownText.visible($0.name, oneLine: true) } ?? "Everyone"
        }
    }

    var body: some View {
        Menu {
            Toggle("Everyone", isOn: Binding(get: { lead == .everyone }, set: { if $0 { choose(.everyone) } }))
            if offersAutomatic {
                Toggle("Automatic", isOn: Binding(get: { lead == .automatic }, set: { if $0 { choose(.automatic) } }))
            }
            if !bots.isEmpty {
                Divider()
                ForEach(bots, id: \.id) { bot in
                    Toggle(ShownText.visible(bot.name, oneLine: true), isOn: Binding(get: { lead == .bot(bot.id) }, set: { if $0 { choose(.bot(bot.id)) } }))
                }
            }
        } label: {
            HStack(spacing: 12) {
                Text("Lead")
                    .foregroundStyle(theme.text)
                Spacer(minLength: 8)
                Text(verbatim: title)
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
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
        .accessibilityLabel("Lead")
        .accessibilityValue(title)
    }
}
