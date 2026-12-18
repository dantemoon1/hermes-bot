import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Settings → Plugins: ours first, then the person's own, then the ones built into Hermes,
/// folded away until asked for.
struct PluginsSettings: View {
    let roster: RosterModel
    let theme: Theme
    /// Held by Settings, so what is owed survives a visit to another page.
    @Binding var model: PluginsModel?
    @State private var showsBuiltIn = false
    @State private var removing: HermesPlugin?
    @State private var isConfirmingRestart = false

    private var server: String { roster.gatewayName ?? "your server" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let model {
                content(model)
            } else if roster.phase != .loaded {
                note("Connect to a server to see its plugins.")
            }
        }
        .task(id: roster.phase == .loaded ? roster.loadCount : nil) {
            guard roster.phase == .loaded else { model = nil; return }
            if model?.isCurrentConnection != true { model = roster.pluginsModel() }
            await model?.load()
        }
        .confirmationDialog("Remove \(removing.map { PluginsModel.title(of: $0.name) } ?? "")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { plugin in
            Button("Remove", role: .destructive) { Task { await model?.remove(plugin) } }
        } message: { plugin in
            Text(PluginsModel.hermie.contains(plugin.name)
                ? "It's deleted from \(server), and Hermie loses what it adds until it's installed again."
                : "It's deleted from \(server). Bots can't use it until it's installed again.")
        }
        // Each button answers the question it shows; the next, if any, follows.
        .alert(model?.review?.title ?? "", isPresented: Binding(get: { model?.review != nil }, set: { _ in }),
               presenting: model?.review) { review in
            if let goAhead = review.goAhead {
                Button("Cancel", role: .cancel) { Task { await model?.answer(review, goAhead: false) } }
                Button(goAhead) { Task { await model?.answer(review, goAhead: true) } }
            } else {
                Button("OK", role: .cancel) { Task { await model?.answer(review, goAhead: false) } }
            }
        } message: { review in
            Text(review.message)
        }
        .confirmationDialog("Restart Hermes?", isPresented: $isConfirmingRestart) {
            Button("Restart") { Task { await model?.restart() } }
        } message: {
            Text("Bots at work on \(server) are interrupted.")
        }
    }

    @ViewBuilder private func content(_ model: PluginsModel) -> some View {
        switch model.phase {
        case .loading:
            ProgressView().controlSize(.small)
        case .failed(let problem):
            note(problem)
            pill("Try Again") { Task { await model.load() } }.padding(.top, 10)
        case .loaded:
            let owesRestart = model.needsRestart || model.isRestarting
            if owesRestart {
                card {
                    HStack {
                        Text(model.isRestarting ? "Restarting Hermes…" : "Restart Hermes to apply changes.")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.text)
                        Spacer(minLength: 12)
                        if model.isRestarting {
                            ProgressView().controlSize(.small)
                        } else {
                            pill("Restart…") { isConfirmingRestart = true }
                                .disabled(!model.busy.isEmpty)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                }
            }
            if let problem = model.problem { note(problem).padding(.top, owesRestart ? 10 : 0) }

            section("Hermie", first: !owesRestart && model.problem == nil)
            card {
                rows(model.ours, model)
                ForEach(Array(model.missing.enumerated()), id: \.element) { index, name in
                    if index > 0 || !model.ours.isEmpty { hairline }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(PluginsModel.title(of: name)).font(.system(size: 14)).foregroundStyle(theme.text)
                            subtitle(PluginsModel.about[name] ?? "")
                        }
                        Spacer(minLength: 12)
                        Text("Not installed").font(.system(size: 12)).foregroundStyle(theme.secondaryText)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                }
            }

            if !model.installed.isEmpty {
                section("Installed")
                card { rows(model.installed, model) }
            }

            if !model.builtIn.isEmpty {
                Button { withAnimation(.snappy(duration: 0.2)) { showsBuiltIn.toggle() } } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(showsBuiltIn ? 90 : 0))
                        Text("Built into Hermes · \(model.builtIn.count)")
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 22)
                .padding(.bottom, 8)
                .padding(.leading, 2)
                if showsBuiltIn {
                    card { rows(model.builtIn, model) }
                }
            }
        }
    }

    @ViewBuilder private func rows(_ plugins: [HermesPlugin], _ model: PluginsModel) -> some View {
        // Switches line up: a list where no row has a menu keeps none of the room for one.
        let hasMenus = plugins.contains { $0.canUpdate || $0.canRemove }
        ForEach(Array(plugins.enumerated()), id: \.element.id) { index, plugin in
            if index > 0 { hairline }
            row(plugin, model, hasMenus: hasMenus)
        }
    }

    private func row(_ plugin: HermesPlugin, _ model: PluginsModel, hasMenus: Bool) -> some View {
        let isBusy = model.busy.contains(plugin.name) || model.isRestarting
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(PluginsModel.title(of: plugin.name))
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                    if !plugin.version.isEmpty {
                        Text(plugin.version).font(.system(size: 12)).foregroundStyle(theme.secondaryText)
                    }
                }
                let summary = PluginsModel.summary(of: plugin)
                if !summary.isEmpty { subtitle(summary) }
            }
            Spacer(minLength: 12)
            if model.busy.contains(plugin.name) {
                ProgressView().controlSize(.small)
            }
            Toggle(PluginsModel.title(of: plugin.name), isOn: Binding(
                get: { plugin.isOn }, set: { on in Task { await model.set(plugin, on: on) } }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            // An on switch is a selection.
            .tint(theme.unread)
            .disabled(isBusy)
            if plugin.canUpdate || plugin.canRemove {
                Menu {
                    if plugin.canUpdate { Button("Update") { Task { await model.update(plugin) } } }
                    if plugin.canUpdate, plugin.canRemove { Divider() }
                    if plugin.canRemove { Button("Remove…", role: .destructive) { removing = plugin } }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(isBusy)
                .accessibilityLabel("More for \(PluginsModel.title(of: plugin.name))")
            } else if hasMenus {
                // Lines the switches up with the rows that have a menu.
                Color.clear.frame(width: 24, height: 24)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func subtitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var hairline: some View { theme.hairline.frame(height: 1).padding(.horizontal, 14) }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 2)
    }

    private func section(_ title: String, first: Bool = false) -> some View {
        Text(title)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .padding(.top, first ? 0 : 22)
            .padding(.bottom, 8)
            .padding(.leading, 2)
    }

    private func card(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        WhenHovered { isHovered in
            Button(action: action) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.text)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(isHovered ? theme.raisedHover : theme.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.hairline))
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}
