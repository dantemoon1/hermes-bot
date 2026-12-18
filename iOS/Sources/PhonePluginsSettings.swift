import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Settings → Plugins on iPhone and iPad: ours, the person's, and Hermes's built-in ones on a
/// page of their own. Swipe or press and hold a plugin to update or remove it.
struct PhonePluginsSettings: View {
    let roster: RosterModel
    /// Held by Settings, so a restart owed is still shown after going back.
    @Binding var model: PluginsModel?
    @State private var removing: HermesPlugin?
    @State private var isConfirmingRestart = false
    @Environment(\.colorScheme) private var scheme

    private var server: String { roster.gatewayName ?? "your server" }

    var body: some View {
        Form {
            if let model {
                switch model.phase {
                case .loading:
                    ProgressView()
                case .failed(let problem):
                    Section {
                        Button("Try Again") { Task { await model.load() } }
                    } footer: {
                        Text(problem)
                    }
                case .loaded:
                    restartSection(model)
                    Section {
                        ForEach(model.ours) { row($0, model) }
                        ForEach(model.missing, id: \.self) { name in
                            LabeledContent {
                                Text("Not installed")
                            } label: {
                                Text(PluginsModel.title(of: name))
                                Text(PluginsModel.about[name] ?? "")
                            }
                        }
                    } header: {
                        Text("Hermie")
                    } footer: {
                        if let problem = model.problem { Text(problem) }
                    }
                    if !model.installed.isEmpty {
                        Section("Installed") { ForEach(model.installed) { row($0, model) } }
                    }
                    if !model.builtIn.isEmpty {
                        Section {
                            NavigationLink {
                                Form {
                                    restartSection(model)
                                    Section {
                                        ForEach(model.builtIn) { row($0, model) }
                                    } footer: {
                                        if let problem = model.problem { Text(problem) }
                                    }
                                }
                                    .settingsPage(Theme(scheme))
                                    .navigationTitle("Built into Hermes")
                                    .navigationBarTitleDisplayMode(.inline)
                            } label: {
                                LabeledContent("Built into Hermes", value: "\(model.builtIn.count)")
                            }
                        }
                    }
                }
            }
        }
        .settingsPage(Theme(scheme))
        .navigationTitle("Plugins")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: roster.phase == .loaded ? roster.loadCount : nil) {
            guard roster.phase == .loaded else { model = nil; return }
            if model?.isCurrentConnection != true { model = roster.pluginsModel() }
            await model?.load()
        }
        .confirmationDialog("Remove \(removing.map { PluginsModel.title(of: $0.name) } ?? "")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { plugin in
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
        .confirmationDialog("Restart Hermes?", isPresented: $isConfirmingRestart, titleVisibility: .visible) {
            Button("Restart") { Task { await model?.restart() } }
        } message: {
            Text("Bots at work on \(server) are interrupted.")
        }
    }

    @ViewBuilder private func restartSection(_ model: PluginsModel) -> some View {
        if model.needsRestart || model.isRestarting {
            Section {
                if model.isRestarting {
                    LabeledContent("Restarting Hermes…") { ProgressView() }
                } else {
                    Button("Restart Hermes…") { isConfirmingRestart = true }
                        .disabled(!model.busy.isEmpty)
                }
            } footer: {
                Text("Restart Hermes to apply changes.")
            }
        }
    }

    private func row(_ plugin: HermesPlugin, _ model: PluginsModel) -> some View {
        let isBusy = model.busy.contains(plugin.name) || model.isRestarting
        return Toggle(isOn: Binding(get: { plugin.isOn }, set: { on in Task { await model.set(plugin, on: on) } })) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(PluginsModel.title(of: plugin.name))
                if !plugin.version.isEmpty {
                    Text(plugin.version).font(.footnote).foregroundStyle(.secondary)
                }
                if model.busy.contains(plugin.name) { ProgressView().controlSize(.mini) }
            }
            let summary = PluginsModel.summary(of: plugin)
            if !summary.isEmpty { Text(summary) }
        }
        // An on switch is a selection.
        .tint(Theme(scheme).unread)
        .disabled(isBusy)
        .swipeActions(edge: .trailing) {
            if plugin.canRemove, !isBusy {
                Button("Remove", role: .destructive) { removing = plugin }
            }
            if plugin.canUpdate, !isBusy {
                Button("Update") { Task { await model.update(plugin) } }
            }
        }
        .contextMenu {
            if plugin.canUpdate { Button("Update", systemImage: "arrow.down.circle") { Task { await model.update(plugin) } } }
            if plugin.canRemove { Button("Remove…", systemImage: "trash", role: .destructive) { removing = plugin } }
        }
    }
}
