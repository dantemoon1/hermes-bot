import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// A single request, never a change to group membership or the bot's defaults.
struct TeamPicker: View {
    let roster: RosterModel
    let lead: Bot
    let choose: (TeamRequest) -> Void
    let automatic: Bool
    @State private var picked: Set<Bot.ID>
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    init(roster: RosterModel, lead: Bot, current: TeamRequest?, choose: @escaping (TeamRequest) -> Void) {
        self.roster = roster
        self.lead = lead
        self.choose = choose
        automatic = current?.automatic == true
        _picked = State(initialValue: current?.automatic == false ? Set(current?.ids ?? []) : [])
    }

    var body: some View {
        let bots = roster.teammates(for: lead)
        let selected = bots.filter { picked.contains($0.id) }
        let theme = Theme(scheme)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("\(lead.title) can share parts of this request with other bots and bring their answers back here.")
                        .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button {
                        finish(bots, automatic: true)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.2").frame(width: 32)
                            Text("Let \(lead.title) choose").fontWeight(.medium)
                            Spacer()
                            if automatic && picked.isEmpty {
                                Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(theme.unread)
                            } else {
                                Image(systemName: "chevron.right").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 14).frame(minHeight: 54).contentShape(Rectangle())
                    }
                    .background(theme.bubble, in: .rect(cornerRadius: 18)).disabled(bots.isEmpty)
                    .accessibilityAddTraits(automatic && picked.isEmpty ? .isSelected : [])
                    LazyVStack(spacing: 0) {
                        ForEach(bots) { bot in
                            let on = picked.contains(bot.id)
                            Button {
                                if on { picked.remove(bot.id) } else { picked.insert(bot.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    BotAvatar(roster.look(for: bot), size: 32)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: bot.title).fontWeight(.medium)
                                        if !bot.description.isEmpty {
                                            Text(verbatim: bot.description).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                        .font(.title3).foregroundStyle(on ? theme.unread : theme.secondaryText.opacity(0.45))
                                }
                                .padding(.horizontal, 14).padding(.vertical, 6).frame(minHeight: 56).contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 2).background(theme.bubble, in: .rect(cornerRadius: 18))
                }
                .buttonStyle(.plain).padding(.horizontal, 20).padding(.vertical, 12)
            }
            .background(theme.canvas)
            .navigationTitle("Bring in bots").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.tint(theme.text) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { finish(selected, automatic: false) }.disabled(selected.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func finish(_ bots: [Bot], automatic: Bool) {
        if let team = TeamRequest(bots: bots, automatic: automatic, lead: lead, roster: roster) {
            choose(team)
        }
        dismiss()
    }
}
