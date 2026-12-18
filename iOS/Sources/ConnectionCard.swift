import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// A bot asking to connect app accounts, add MCP servers or install plugins and skills:
/// one row per target, each with the one move Hermes's state allows, and Skip all and
/// Continue at the foot. Ported from the Mac's card, laid out for a phone's width: a row's
/// buttons sit under what it is about.
struct ConnectionCard: View {
    @State private var catalog: [ConnectorCatalogEntry] = []
    let asked: ChatQuestions.Asked
    let connection: ConnectionRequest
    let target: ChatTarget
    let look: AvatarLook?
    let gatewayName: String
    let mayAct: () -> Bool
    let retry: (String) -> Bool
    let opened: (String) -> Void
    /// Every field each row has asked for while the card may be answered, kept by the
    /// gateway's `ConnectionMemory`.
    let askedFields: [String: [ConnectionTarget.Field]]
    /// What was typed into a row's plain field, kept by the chat while the card waits.
    let draft: (String, String) -> String?
    let setDraft: (String, String, String?) -> Void
    let clearDrafts: (String) -> Void
    let respond: (ConnectionAnswer) -> Bool
    /// What is typed into each row's secret fields, by row and field: only here, and emptied
    /// once sent or skipped, and when the card goes.
    @State private var secrets: [String: [String: String]] = [:]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL

    var body: some View {
        let theme = Theme(scheme)
        let targets = connection.withIcons(from: catalog).targets
        let isDirectory = connection.suggested != nil && targets.isEmpty
        Card(theme) {
            CardHeader(symbol: "link", title: title, waits: nil, since: asked.asked, until: connection.deadline, theme: theme)
            requestedBy(theme)
            if isDirectory {
                // The directory card: every app the gateway can connect. This app has no such list.
                note("info.circle", "\(target.speakerTitle) wants to show the apps you can connect. Hermie can't list them here yet; connect them in Hermes's own app, then press Continue.", theme)
                if let suggested = connection.suggested, !suggested.isEmpty {
                    ForEach(Array(suggested.enumerated()), id: \.offset) { _, slug in
                        let entry = catalog.first { $0.slug == slug }
                        HStack {
                            ConnectionLogo(sources: entry?.iconSources ?? [], fallback: "app").frame(width: 26, height: 26)
                            Text(verbatim: ShownText.visible(entry?.name ?? slug, oneLine: true))
                        }
                    }
                }
            }
            ForEach(targets) { row($0, theme) }
            if let problem = asked.problem {
                note("exclamationmark.circle", problem, theme)
            }
            if !targets.isEmpty {
                Text(Self.progress(of: targets))
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundStyle(theme.secondaryText)
            }
            HStack(spacing: 8) {
                let open = targets.filter(isSkippable)
                if open.count > 1 {
                    CardButton("Skip all", theme: theme) {
                        if respond(ConnectionAnswer(moves: Dictionary(open.map { ($0.name, .skip) }, uniquingKeysWith: { first, _ in first }))) {
                            secrets = [:]
                            for target in open { clearDrafts(target.name) }
                        }
                    }
                }
                // At zero progress, Skip all already handles the whole list.
                let canContinue = open.count < 2 || targets.contains { $0.isResolved || $0.state == .notConnected }
                CardButton("Continue", isPrimary: isDirectory || connection.allResolved, theme: theme) {
                    if respond(ConnectionAnswer(isContinue: true)) { secrets = [:] }
                }
                .disabled(!canContinue).opacity(canContinue ? 1 : 0.4)
            }
        }
        .disabled(asked.isMoving)
        .task(id: asked.instance) {
            catalog = []
            let entries = await asked.connectorCatalog(for: target)
            if !Task.isCancelled { catalog = entries }
        }
        .onDisappear { secrets = [:] }
    }

    static func progress(of targets: [ConnectionTarget]) -> String {
        "\(targets.filter(\.isResolved).count) of \(targets.count) done"
    }

    private var title: String {
        let targets = connection.targets
        let kinds = Set(targets.map(\.kind))
        let one = targets.count == 1
        if targets.isEmpty || kinds == [.connector] { return one ? "Connect an app" : "Connect apps" }
        if kinds == [.mcp] { return one ? "Add an MCP server" : "Add MCP servers" }
        if kinds == [.plugin] { return one ? "Install a plugin" : "Install plugins" }
        if kinds == [.skill] { return one ? "Install a skill" : "Install skills" }
        if kinds.isSubset(of: [.plugin, .skill]) { return "Install plugins & skills" }
        if kinds.isSubset(of: [.connector, .mcp]) { return "Connect apps & servers" }
        return "Connect apps & add tools"
    }

    /// "Requested by [face] Bot · On Gateway"
    private func requestedBy(_ theme: Theme) -> some View {
        HStack(spacing: 5) {
            Text("Requested by").foregroundStyle(theme.secondaryText)
            if let look { BotAvatar(look, size: 15) }
            Text(verbatim: target.speakerTitle).foregroundStyle(theme.text).lineLimit(1)
            Text("· On").foregroundStyle(theme.secondaryText)
            Text(verbatim: gatewayName).foregroundStyle(theme.text).lineLimit(1).truncationMode(.middle)
        }
        .font(.system(size: 14))
    }

    /// Every value the row has asked for while the card has been open.
    private func fields(of target: ConnectionTarget) -> [ConnectionTarget.Field] {
        ConnectionTarget.merged(askedFields[target.name] ?? [], with: target.fields)
    }

    private func name(of target: ConnectionTarget) -> String {
        ShownText.visible(target.title ?? ChatQuestions.title(of: target.name), oneLine: true)
    }

    /// The person can still skip it: anything not done one way or the other.
    private func isSkippable(_ target: ConnectionTarget) -> Bool {
        ![.connected, .skipped, .notConnected].contains(target.state)
    }

    @ViewBuilder
    private func row(_ target: ConnectionTarget, _ theme: Theme) -> some View {
        let isDone = target.state == .connected || target.state == .skipped
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                ConnectionLogo(sources: target.iconSources, fallback: symbol(target))
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 32, height: 32)
                    .background(theme.raised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.hairline))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: name(of: target))
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(target.state == .skipped ? theme.secondaryText : theme.text)
                            .lineLimit(1)
                        if target.kind == .connector, let alias = target.alias {
                            Text(verbatim: "· " + ShownText.visible(alias, oneLine: true))
                                .font(.system(size: 14))
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(1)
                        }
                    }
                    if !isDone {
                        Text(verbatim: Self.showsSubtitle(for: target) ? "\(kindLabel(target)) · \(subtitle(target))" : kindLabel(target))
                            .font(.system(size: 13))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if target.state == .connected {
                    Label(doneLabel(target), systemImage: target.caveat == nil ? "checkmark" : "exclamationmark.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                } else if target.state == .skipped {
                    Text("Skipped").font(.system(size: 14)).foregroundStyle(theme.secondaryText)
                }
            }
            if !isDone {
                details(target, theme)
                if isSkippable(target) {
                    HStack(spacing: 8) {
                        CardButton("Skip", theme: theme) {
                            if respond(ConnectionAnswer(moves: [target.name: .skip])) {
                                secrets[target.name] = nil
                                clearDrafts(target.name)
                            }
                        }
                        actionButton(target, theme)
                    }
                }
            } else if target.state == .connected, let caveat = target.caveat {
                note("exclamationmark.triangle", "Done, but \(caveat).", theme)
            }
        }
        .padding(isDone ? 9 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.codeBlock, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.hairline))
        .opacity(target.state == .skipped ? 0.7 : 1)
    }

    /// Fields are asked for where approving (or trying again) sends them.
    private func asksForValues(_ target: ConnectionTarget) -> Bool {
        guard target.kind != .connector, !fields(of: target).isEmpty, target.canBeApproved else { return false }
        return target.move == .approve || target.move == .retry
    }

    @ViewBuilder
    private func details(_ target: ConnectionTarget, _ theme: Theme) -> some View {
        if let description = target.description {
            Text(verbatim: ShownText.visible(description, oneLine: false, prose: true))
                .font(.system(size: 14))
                .foregroundStyle(theme.text)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let launch = target.launch {
            // What it will run or contact, where, and with which variables, as the gateway gives it.
            VStack(alignment: .leading, spacing: 4) {
                if launch.isRemote {
                    note("server.rack", "Server · " + ShownText.visible(launch.target, oneLine: true), theme)
                } else {
                    Text("Runs").font(.system(size: 13)).foregroundStyle(theme.secondaryText)
                    CardWell(text: launch.target, oneLine: false, theme: theme)
                }
                if let cwd = launch.cwd {
                    Text(verbatim: "In " + ShownText.visible(cwd, oneLine: true))
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(theme.secondaryText)
                }
                if !launch.env.isEmpty {
                    // Every name, however many: they are part of what is approved.
                    Text(verbatim: "With " + launch.env.map { ShownText.visible($0, oneLine: true) }.joined(separator: ", "))
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if target.kind == .mcp, target.move == .approve || target.move == .retry, !target.canBeApproved {
            note("exclamationmark.triangle", "Hermes didn't say what this server would run, so it can't be added from here.", theme)
        }
        if let source = target.source {
            sourceLines(target, source, theme)
        }
        if !target.tools.isEmpty {
            let shown = target.tools.prefix(3).map { String(ShownText.visible($0, oneLine: true).prefix(40)) }.joined(separator: ", ")
            let more = target.tools.count > 3 ? " +\(target.tools.count - 3) more" : ""
            note("wrench.and.screwdriver", "Adds: \(shown)\(more)", theme)
        }
        if let scan = target.scan {
            note("exclamationmark.triangle", "Security scan: \(scan)", theme)
        }
        if case .open(let url) = target.move {
            note("globe", "\(ShownText.visible(url.host ?? "", oneLine: true))", theme)
            if target.state == .initiated, asked.opened.contains(target.name) {
                note("hourglass", "Waiting for you to finish in your browser…", theme)
            }
        } else if target.hasUnopenableLink, target.state == .pending || target.state == .initiated {
            note("exclamationmark.triangle", "Hermie won't open this sign-in link: it isn't a secure web address.", theme)
        }
        if let detail = target.detail, target.state != .connected {
            note(target.state == .failed || target.state == .expired ? "exclamationmark.triangle" : "info.circle", detail, theme)
        }
        if asksForValues(target) {
            ForEach(fields(of: target)) { fieldRow(target, $0, theme) }
        }
    }

    static func showsSubtitle(for target: ConnectionTarget) -> Bool {
        target.state != .expired || target.detail == nil
    }

    @ViewBuilder
    private func sourceLines(_ target: ConnectionTarget, _ source: ConnectionTarget.Source, _ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let repo = source.repo {
                let commit = source.sha.map { " @ " + String(ShownText.visible($0, oneLine: true).prefix(12)) } ?? ""
                let folder = source.subdir.map { " · " + ShownText.visible($0, oneLine: true) } ?? ""
                Text(verbatim: ShownText.visible(repo, oneLine: true) + commit + folder)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(2)
                if target.kind == .plugin, source.pinnedCommit == nil {
                    note("exclamationmark.triangle", "Hermes didn't give the exact commit, so it can't be installed from here.", theme)
                }
            } else if target.kind == .skill {
                Text(verbatim: "From the skills hub: " + ShownText.visible(target.name, oneLine: true))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(2)
            } else {
                note("exclamationmark.triangle", "Hermes didn't say where this comes from, so it can't be installed from here.", theme)
            }
            // The bot by its name, not its id on the gateway.
            let into = source.targetProfile.map { "Installs into \($0 == self.target.profile ? self.target.speakerTitle : ShownText.visible($0, oneLine: true))" }
            let platforms = source.platforms.isEmpty ? nil : "For " + source.platforms.map(Self.platform).joined(separator: ", ")
            let line = [into, platforms].compactMap { $0 }.joined(separator: " · ")
            if !line.isEmpty {
                Text(verbatim: line)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(2)
            }
        }
    }

    /// A platform as people write it.
    static func platform(_ name: String) -> String {
        switch name.lowercased() {
        case "macos", "darwin": "macOS"
        case "linux": "Linux"
        case "windows", "win32": "Windows"
        default: ShownText.visible(name, oneLine: true)
        }
    }

    @ViewBuilder
    private func fieldRow(_ target: ConnectionTarget, _ field: ConnectionTarget.Field, _ theme: Theme) -> some View {
        let label = ShownText.visible(field.name, oneLine: true)
        let prompt = field.prompt.map { ShownText.visible($0, oneLine: true) }
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: label)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                Spacer()
                Text(field.isSecret ? (field.isRequired ? "Required · secret" : "Optional · secret") : field.isRequired ? "Required" : "Optional")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
            }
            Group {
                if field.isSecret {
                    SecretField(placeholder: prompt ?? "Paste value for \(label)", value: binding(target, field), canReveal: true, theme: theme)
                } else {
                    TextField(prompt ?? label, text: binding(target, field))
                        .font(.system(size: 15, design: .monospaced))
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(.horizontal, 12)
            .frame(height: 42)
            .background(theme.composer, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.hairline))
        }
    }

    @ViewBuilder
    private func actionButton(_ target: ConnectionTarget, _ theme: Theme) -> some View {
        switch target.move {
        case .none:
            // A link refused here is said so in the row; nothing is under way to show.
            if !target.hasUnopenableLink {
                Text(workingLabel(target))
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .frame(maxWidth: .infinity)
            }
        case .open(let url):
            CardButton(asked.opened.contains(target.name) ? "Open again ↗" : openLabel(target), isPrimary: true, theme: theme) {
                // A tap, not in the moment the card came, and only an address checked as safe.
                guard mayAct() else { return }
                opened(target.name)
                openURL(url)
            }
        case .approve:
            if target.canBeApproved {
                CardButton(approveLabel(target), isPrimary: true, theme: theme) { approve(target) }
                    .disabled(!isFilled(target))
                    .opacity(isFilled(target) ? 1 : 0.5)
            }
        case .retry:
            let can = target.retriesByReissue || (target.canBeApproved && isFilled(target))
            CardButton("Retry", isPrimary: true, theme: theme) {
                if target.retriesByReissue {
                    // A sign-in is minted afresh by the gateway; its link is opened only on a tap.
                    _ = retry(target.name)
                } else {
                    approve(target)
                }
            }
            .disabled(!can)
            .opacity(can ? 1 : 0.5)
        }
    }

    /// What has been typed into a field: a secret here, anything else as the chat keeps it.
    private func typed(_ target: ConnectionTarget, _ field: ConnectionTarget.Field) -> String? {
        field.isSecret ? secrets[target.name]?[field.name] : draft(target.name, field.name)
    }

    private func isFilled(_ target: ConnectionTarget) -> Bool {
        !fields(of: target).contains { $0.isRequired && !$0.isFilled(typed: typed(target, $0)) }
    }

    /// Approves a row (or runs it again) with every value it has asked for: the one rule for
    /// what is sent is the field's own (`Field.value(typed:)`), so a secret's default never
    /// goes. A plugin is pinned to the commit the card showed.
    private func approve(_ target: ConnectionTarget) {
        var sent: [String: String] = [:]
        for field in fields(of: target) {
            let value = field.value(typed: typed(target, field))
            if !value.isEmpty { sent[field.name] = value }
        }
        if target.kind == .plugin, let commit = target.source?.pinnedCommit { sent["ref"] = commit }
        if respond(ConnectionAnswer(moves: [target.name: .approve(values: sent)])) { secrets[target.name] = nil }
    }

    private func approveLabel(_ target: ConnectionTarget) -> String {
        switch target.action {
        case .install: "Install"
        case .enable: "Enable"
        case .authorize: "Authorize"
        case .reconnect, .connect: "Connect"
        }
    }

    private func openLabel(_ target: ConnectionTarget) -> String {
        target.action == .install || target.action == .enable ? "Open in browser ↗" : "Open sign-in ↗"
    }

    /// What a row with nothing to do says: the gateway is at work on it.
    private func workingLabel(_ target: ConnectionTarget) -> String {
        if target.state == .pending { return "Getting the sign-in link…" }
        return switch target.action {
        case .install: "Installing…"
        case .enable: "Enabling…"
        case .authorize: "Authorizing…"
        case .connect, .reconnect: "Connecting…"
        }
    }

    private func binding(_ target: ConnectionTarget, _ field: ConnectionTarget.Field) -> Binding<String> {
        Binding {
            field.value(typed: typed(target, field))
        } set: { value in
            if field.isSecret { secrets[target.name, default: [:]][field.name] = value } else { setDraft(target.name, field.name, value) }
        }
    }

    private func symbol(_ target: ConnectionTarget) -> String {
        switch target.kind {
        case .connector: "app.badge"
        case .mcp: "server.rack"
        case .plugin: "puzzlepiece.extension"
        case .skill: "sparkles"
        }
    }

    private func kindLabel(_ target: ConnectionTarget) -> String {
        let kind = switch target.kind {
        case .connector: "Hosted app"
        case .mcp: "MCP server"
        case .plugin: "Plugin"
        case .skill: "Skill"
        }
        let tier: String? = switch target.tier {
        case .official: "Official"
        case .verified: "Verified"
        case .community: "Community"
        case nil: nil
        }
        return tier.map { "\($0) · \(kind)" } ?? kind
    }

    private func subtitle(_ target: ConnectionTarget) -> String {
        switch target.state {
        case .connected: return kindLabel(target)
        case .skipped: return "Skipped"
        case .expired: return "The sign-in ran out of time"
        case .notConnected: return "Not connected"
        case .failed: return "Didn't work"
        case .pending, .initiated:
            return switch target.action {
            case .connect: "Connect your account"
            case .reconnect: "Sign in again"
            case .authorize: "Authorize"
            case .install: "Install on \(gatewayName)"
            case .enable: "Enable on \(gatewayName)"
            }
        }
    }

    private func doneLabel(_ target: ConnectionTarget) -> String {
        switch target.action {
        case .install: "Installed"
        case .enable: "Enabled"
        case .authorize: "Authorized"
        case .connect, .reconnect: "Connected"
        }
    }

    private func note(_ symbol: String, _ text: String, _ theme: Theme) -> some View {
        Label { Text(verbatim: ShownText.visible(text, oneLine: false, prose: true)) } icon: { Image(systemName: symbol) }
            .font(.system(size: 14))
            .foregroundStyle(theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}
