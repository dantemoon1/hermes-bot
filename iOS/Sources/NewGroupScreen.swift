import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Making a group chat: a name, two to six of the gateway's bots, and who answers what
/// names no bot. A group's bots are fixed once it is made.
struct NewGroupScreen: View {
    let roster: RosterModel
    /// The group was made: its chat is opened.
    let made: (String) -> Void
    @State private var name = ""
    @State private var picked: Set<Bot.ID> = []
    /// Who answers what names no bot. Everyone, as Hermes has a new group.
    @State private var lead = GroupLead.everyone
    @State private var problem: String?
    @State private var isCreating = false
    /// One id for this sheet's group, so trying again makes no second one.
    @State private var id = UUID().uuidString.lowercased()
    @FocusState private var isNaming: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    private var canCreate: Bool {
        !isCreating && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (GroupSupport.fewestMembers...GroupSupport.mostMembers).contains(picked.count)
    }

    var body: some View {
        let theme = Theme(scheme)
        let bots = roster.seatableBots
        let chosen = bots.filter { picked.contains($0.id) }
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    Group {
                        if chosen.isEmpty {
                            Circle()
                                .strokeBorder(theme.hairline, style: StrokeStyle(lineWidth: 1.5, dash: [5, 5]))
                                .frame(width: 72, height: 72)
                        } else {
                            GroupFaces(looks: chosen.map { roster.look(for: $0) }, size: 72, ground: theme.canvas)
                        }
                    }
                    .frame(height: 80)
                    .padding(.top, 12)

                    TextField("Name the group", text: $name)
                        .font(.system(size: 19, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .submitLabel(.done)
                        .focused($isNaming)
                        // Done only puts the keyboard away: there are bots still to pick.
                        .onSubmit { isNaming = false }
                        .padding(.horizontal, 16)
                        .frame(height: 52)
                        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
                        .padding(.top, 18)

                    card(theme) {
                        VStack(spacing: 0) {
                            ForEach(Array(bots.enumerated()), id: \.element.id) { index, bot in
                                if index > 0 { theme.hairline.frame(height: 1).padding(.leading, 60) }
                                botRow(bot, theme)
                            }
                        }
                    }
                    .padding(.top, 18)

                    if roster.groupState.support?.setsRouting == true {
                        card(theme) {
                            LeadRow(lead: lead, bots: chosen.map { ($0.id, $0.title) }, offersAutomatic: roster.picksGroupLeads, theme: theme) { lead = $0 }
                        }
                        .padding(.top, 14)
                    }

                    Text(problem ?? (bots.count < GroupSupport.fewestMembers
                        ? "A group needs two bots, and this gateway has one to put in it."
                        : "Two to six bots. A group's bots can't be changed once it is made."))
                        .font(.system(size: 14))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 14)
                        .padding(.horizontal, 8)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .disabled(isCreating)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(theme.canvas)
            .navigationTitle("New Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Not while it is being made: it would be made all the same.
                    Button("Cancel") { dismiss() }.disabled(isCreating)
                }
                // In the bar, where the keyboard never covers it.
                ToolbarItem(placement: .confirmationAction) {
                    Button(isCreating ? "Creating…" : "Create", action: create)
                        .disabled(!canCreate)
                }
            }
        }
        .interactiveDismissDisabled(isCreating)
        .onAppear { isNaming = true }
    }

    private func botRow(_ bot: Bot, _ theme: Theme) -> some View {
        let isIn = picked.contains(bot.id)
        let isFull = !isIn && picked.count >= GroupSupport.mostMembers
        return Button {
            if isIn {
                picked.remove(bot.id)
                // A bot taken out again leads nothing.
                if lead == .bot(bot.id) { lead = .everyone }
            } else if !isFull {
                picked.insert(bot.id)
            }
        } label: {
            HStack(spacing: 12) {
                BotAvatar(roster.look(for: bot), size: 32)
                Text(verbatim: bot.title)
                    .font(.system(size: 17))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: isIn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(isIn ? theme.unread : theme.secondaryText.opacity(0.6))
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(DetailsRowStyle())
        .opacity(isFull ? 0.45 : 1)
        .disabled(isFull)
        .sensoryFeedback(.selection, trigger: isIn)
        .accessibilityLabel(bot.title)
        .accessibilityAddTraits(isIn ? .isSelected : [])
    }

    private func card(_ theme: Theme, @ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
    }

    private func create() {
        guard canCreate else { return }
        isCreating = true
        problem = nil
        // In the roster's order, whatever order they were ticked in.
        let members = roster.seatableBots.filter { picked.contains($0.id) }
        let id = id
        Task {
            if let why = await roster.makeGroup(named: name.trimmingCharacters(in: .whitespacesAndNewlines), of: members, id: id, lead: lead) {
                problem = "Couldn't make the group. \(why)"
                isCreating = false
            } else {
                dismiss()
                made(id)
            }
        }
    }
}
