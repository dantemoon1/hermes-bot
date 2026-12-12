import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Choosing a provider, shown in place of the app when the gateway cannot run a model yet,
/// and from Settings. The Mac's step in the shape of this app's connect screen: one column,
/// one card, one filled button. Browser sign-ins open in the phone's browser.
struct ProviderSetupScreen: View {
    let roster: RosterModel
    @State private var step = Step.list
    @State private var providers: [SetupProvider] = []
    @State private var listIsLoading = true
    @State private var listProblem: String?
    @State private var chosen: SetupProvider.ID?
    @State private var query = ""
    @State private var key = ""
    @State private var code = ""
    @State private var notice: Notice?
    @State private var isBusy = false
    /// Counts moves between steps, so something answered late knows the screen moved on.
    @State private var moves = 0
    @State private var copied = 0
    @State private var showsCopied = false
    @State private var presence = Presence()
    @FocusState private var focus: Field?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL

    private enum Field { case search, key, code }

    private enum Step: Equatable {
        case list
        case key(SetupProvider)
        case signIn(ActiveSignIn)
        case connected(SetupProvider, checked: Bool)
    }

    private struct ActiveSignIn: Equatable {
        let provider: SetupProvider
        let start: SignInStart
        var failed = false
    }

    private struct Notice: Equatable {
        var text: String
        var checks: [String] = []
    }

    var body: some View {
        let theme = Theme(scheme)
        ScrollView {
            VStack(spacing: 0) {
                BotAvatar(.main, size: 72, isWorking: isBusy || waitingForSignIn)
                    .padding(.top, 56)
                Text(title)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .padding(.top, 20)
                subtitle(theme)
                    .font(.system(size: 15))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)

                Group {
                    switch step {
                    case .list: providerList(theme)
                    case .key(let provider): keyCard(provider, theme)
                    case .signIn(let active): signInCard(active, theme)
                    case .connected(let provider, let checked): connectedCard(provider, checked: checked, theme)
                    }
                }
                .padding(.top, 28)

                Button(action: act) { Text(buttonTitle) }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canAct)
                    .padding(.top, 20)

                if let other = otherWay {
                    Button(other.title, action: other.go)
                        .buttonStyle(.plain)
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .padding(.top, 16)
                        .disabled(isBusy)
                }

                VStack(alignment: .leading, spacing: 4) {
                    if let notice {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "exclamationmark.circle")
                                .foregroundStyle(.red)
                            Text(notice.text)
                        }
                        ForEach(notice.checks, id: \.self) { check in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("•")
                                Text(check)
                            }
                            .padding(.leading, 24)
                        }
                    }
                }
                .font(.system(size: 14))
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.top, 18)
                .accessibilityElement(children: .combine)
            }
            .frame(maxWidth: 400)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(theme.canvas.ignoresSafeArea())
        .background {
            if case .signIn(let active) = step, !active.failed {
                Color.clear.frame(width: 0, height: 0).task(id: active) { await poll(active) }
            }
        }
        .onChange(of: query) {
            if !visibleProviders.contains(where: { $0.id == chosen }) { chosen = visibleProviders.first?.id }
        }
        .task(loadProviders)
        .onAppear { presence.gone = false }
        .onDisappear {
            presence.gone = true
            guard case .signIn(let active) = step, !active.failed else { return }
            let roster = roster
            let provider = active.provider.id
            let session = active.start.session
            Task { await roster.leaveProviderSignIn(provider: provider, session: session) }
        }
        .task(id: copied) {
            guard copied > 0 else { return }
            showsCopied = true
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { showsCopied = false }
        }
    }

    // MARK: What each step says

    private var title: String {
        switch step {
        case .list: "Choose a provider"
        case .key(let provider): "Connect \(provider.name)"
        case .signIn(let active): "Sign in to \(active.provider.name)"
        case .connected(_, let checked): checked ? "Connected" : "Key saved"
        }
    }

    @ViewBuilder
    private func subtitle(_ theme: Theme) -> some View {
        switch step {
        case .list:
            Text("Pick where your bots get their models.")
        case .key(let provider):
            HStack(spacing: 6) {
                Text(verbatim: provider.name)
                Button("Change") { goBackToList(from: provider) }
                    .buttonStyle(.plain)
                    .underline()
                    .disabled(isBusy)
            }
        case .signIn(let active):
            switch active.start {
            case .deviceCode: Text("Enter this code in your browser.")
            case .pastedCode:
                if active.failed { EmptyView() } else { Text("Paste the code from your browser.") }
            }
        case .connected(let provider, let checked):
            if checked {
                Text("Hermes is ready.")
            } else {
                Text("\(provider.name) couldn't be checked from here. You'll know it works when your bot replies.")
            }
        }
    }

    private var buttonTitle: String {
        if case .signIn(let active) = step, active.failed { return "Try Again" }
        return switch step {
        case .list: listProblem == nil ? "Continue" : "Try Again"
        case .key: isBusy ? "Checking…" : "Continue"
        case .signIn(let active):
            switch active.start {
            case .deviceCode: "Open Sign-In"
            case .pastedCode: isBusy ? "Signing In…" : "Sign In"
            }
        case .connected: roster.providerAddedFromSettings ? "Done" : "Start"
        }
    }

    private var canAct: Bool {
        guard !isBusy else { return false }
        switch step {
        case .list:
            if listProblem != nil { return true }
            return visibleProviders.contains { $0.id == chosen }
        case .key: return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .signIn(let active):
            if active.failed { return true }
            switch active.start {
            case .deviceCode: return true
            case .pastedCode: return !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        case .connected: return true
        }
    }

    private var otherWay: (title: String, go: () -> Void)? {
        switch step {
        case .list, .key:
            if roster.providerAddedFromSettings { return ("Cancel", { roster.cancelAddingProvider() }) }
            return ("Skip for now", { roster.skipProvider() })
        case .signIn(let active): return ("Back to providers", { backToProviders(active) })
        case .connected: return ("Add another provider", {
            query = ""
            go(to: .list)
            Task { await loadProviders() }
        })
        }
    }

    // MARK: The steps

    private var visibleProviders: [SetupProvider] {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return providers }
        return providers.filter { $0.name.range(of: typed, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    private func providerList(_ theme: Theme) -> some View {
        card(theme) {
            VStack(spacing: 0) {
                if listProblem == nil {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 16))
                            .foregroundStyle(theme.secondaryText)
                        TextField("Search providers…", text: $query)
                            .font(.system(size: 17))
                            .foregroundStyle(theme.text)
                            .autocorrectionDisabled()
                            .submitLabel(.continue)
                            .focused($focus, equals: .search)
                            .onSubmit(act)
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(theme.secondaryText)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear")
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 50)
                    Rectangle().fill(theme.hairline).frame(height: 1)
                }

                if listIsLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .frame(height: 300)
                } else if listProblem != nil {
                    Color.clear.frame(height: 120)
                } else if visibleProviders.isEmpty {
                    Text(providers.isEmpty ? "Every provider is already connected." : "No matching providers")
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 120)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(visibleProviders) { provider in
                                Button { chosen = provider.id } label: {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: provider.name)
                                                .font(.system(size: 17, weight: .medium))
                                                .foregroundStyle(theme.text)
                                            Text(detail(for: provider))
                                                .font(.system(size: 14))
                                                .foregroundStyle(theme.secondaryText)
                                        }
                                        .lineLimit(1)
                                        Spacer(minLength: 8)
                                        if chosen == provider.id {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(theme.text)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .frame(height: 60)
                                    .background(theme.chosen.opacity(chosen == provider.id ? 1 : 0), in: RoundedRectangle(cornerRadius: 10))
                                    .contentShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(chosen == provider.id ? .isSelected : [])
                            }
                        }
                        .padding(4)
                    }
                    // One sign-in begins at a time: a choice made while one starts would not be it.
                    .disabled(isBusy)
                    .frame(height: 300)
                }
            }
        }
    }

    private func detail(for provider: SetupProvider) -> String {
        switch provider.way {
        case .deviceCode, .pastedCode: "Sign in with browser"
        case .key: "API key"
        }
    }

    private func signInCard(_ active: ActiveSignIn, _ theme: Theme) -> some View {
        VStack(spacing: 12) {
            card(theme) {
                switch active.start {
                case .deviceCode(_, let userCode, _, _):
                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            Spacer()
                            Text(verbatim: userCode)
                                .font(.system(size: 22, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.text)
                                .textSelection(.enabled)
                            Button(showsCopied ? "Copied" : "Copy") {
                                UIPasteboard.general.string = userCode
                                copied += 1
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 14))
                            .foregroundStyle(theme.text)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(theme.raised, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.hairline))
                            Spacer()
                        }
                        .padding(.vertical, 16)
                        Rectangle().fill(theme.hairline).frame(height: 1)
                        HStack(spacing: 8) {
                            if !active.failed { ProgressView() }
                            Text(active.failed ? "That sign-in did not finish." : "Waiting for you to finish in your browser…")
                                .foregroundStyle(theme.secondaryText)
                            Spacer()
                        }
                        .font(.system(size: 15))
                        .padding(.horizontal, 16)
                        .frame(height: 50)
                    }
                case .pastedCode:
                    field("Code", theme) {
                        TextField("Paste code", text: $code)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .focused($focus, equals: .code)
                            .onSubmit(act)
                            .disabled(isBusy || active.failed)
                    }
                }
            }
            if !active.failed, case .pastedCode(_, let page, _) = active.start {
                Button("Open browser again ↗") { openURL(page) }
                    .buttonStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .underline()
            }
        }
    }

    private func keyCard(_ provider: SetupProvider, _ theme: Theme) -> some View {
        VStack(spacing: 12) {
            card(theme) {
                field("API key", theme) {
                    SecureField("Paste API key", text: $key)
                        .submitLabel(.go)
                        .focused($focus, equals: .key)
                        .onSubmit(act)
                        .disabled(isBusy)
                }
            }
            if let help = provider.helpURL {
                Button("Get a key ↗") { openURL(help) }
                    .buttonStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .underline()
            }
        }
    }

    private func connectedCard(_ provider: SetupProvider, checked: Bool, _ theme: Theme) -> some View {
        card(theme) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: provider.name)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(theme.text)
                    Text(isKey(provider) ? "Key saved" : "Signed in")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.secondaryText)
                }
                Spacer()
                Image(systemName: "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(checked ? .green : theme.secondaryText)
            }
            .padding(.horizontal, 16)
            .frame(height: 64)
        }
    }

    private func card(_ theme: Theme, @ViewBuilder content: () -> some View) -> some View {
        content()
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 14))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.bubbleEdge))
    }

    private func field(_ label: String, _ theme: Theme, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .foregroundStyle(theme.text)
                .frame(width: 84, alignment: .leading)
            content()
                .foregroundStyle(theme.text)
        }
        .font(.system(size: 17))
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private var waitingForSignIn: Bool {
        if case .signIn(let active) = step, !active.failed, case .deviceCode = active.start { return true }
        return false
    }

    private func sanitized(_ message: String) -> String {
        var text = message
        // Anything typed as a credential is never shown back in a gateway's words.
        for secret in [key, code] where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "•••")
        }
        return text
    }

    // MARK: What it does

    private func loadProviders() async {
        listIsLoading = true
        listProblem = nil
        do {
            let listed = try await roster.setupProviders()
            providers = listed
            listIsLoading = false
            if chosen == nil || !listed.contains(where: { $0.id == chosen }) { chosen = listed.first?.id }
        } catch {
            providers = []
            listIsLoading = false
            listProblem = problemText(error)
            notice = Notice(text: listProblem ?? "The providers couldn't be read.")
        }
    }

    private func problemText(_ error: any Error) -> String {
        if case GatewayError.rejected(_, let message) = error { return message }
        if case GatewayError.timedOut = error { return "The gateway took too long to answer." }
        return roster.text(for: error)
    }

    private func act() {
        guard canAct else { return }
        notice = nil
        switch step {
        case .list:
            if listProblem != nil {
                Task { await loadProviders() }
                return
            }
            guard let provider = visibleProviders.first(where: { $0.id == chosen }) else { return }
            switch provider.way {
            case .key: go(to: .key(provider))
            case .deviceCode, .pastedCode: beginSignIn(provider)
            }
        case .key(let provider):
            connectKey(provider)
        case .signIn(let active):
            if active.failed {
                beginSignIn(active.provider)
                return
            }
            switch active.start {
            case .deviceCode(_, _, let page, _): openURL(page)
            case .pastedCode: submitCode(active)
            }
        case .connected:
            roster.providerConnected()
        }
    }

    private func beginSignIn(_ provider: SetupProvider) {
        isBusy = true
        let presence = presence
        Task {
            defer { isBusy = false }
            do {
                let start = try await roster.startProviderSignIn(provider.id)
                let mayStart: Bool
                if case .list = step { mayStart = true }
                else if case .signIn(let current) = step { mayStart = current.provider == provider && current.failed }
                else { mayStart = false }
                guard mayStart, !presence.gone else {
                    Task { await roster.cancelProviderSignIn(session: start.session) }
                    return
                }
                code = ""
                go(to: .signIn(ActiveSignIn(provider: provider, start: start)))
                openURL(start.page)
            } catch {
                if case .list = step {
                    notice = Notice(text: sanitized(problemText(error)))
                } else if case .signIn(let current) = step, current.provider == provider, current.failed {
                    notice = Notice(text: sanitized(problemText(error)))
                }
            }
        }
    }

    private func connectKey(_ provider: SetupProvider) {
        guard case .key = provider.way else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                switch try await roster.connectProviderKey(key, provider: provider) {
                case .refused(let message):
                    guard case .key(let now) = step, now == provider else { return }
                    notice = Notice(
                        text: message == "The provider refused that key." ? "That key wasn't accepted. Check it and try again." : sanitized(message),
                        checks: [
                            "Make sure the whole key was copied.",
                            "Check that the key is still active on \(provider.name).",
                        ])
                case .saved(let checked):
                    guard case .key(let now) = step, now == provider else { return }
                    clearSecrets()
                    go(to: .connected(provider, checked: checked))
                }
            } catch {
                if case .key(let now) = step, now == provider { notice = Notice(text: sanitized(problemText(error))) }
            }
        }
    }

    private func submitCode(_ active: ActiveSignIn) {
        guard case .pastedCode(let session, _, _) = active.start else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let status = try await roster.submitProviderSignInCode(code, provider: active.provider.id, session: session)
                await settle(status, for: active)
            } catch is CancellationError {
                return
            } catch {
                if case .signIn(let now) = step, now == active { notice = Notice(text: sanitized(problemText(error))) }
            }
        }
    }

    /// Asks after a browser sign-in while it is on screen. A pkce sign-in can finish by
    /// itself, so this runs beside the code field as well as on the device-code step.
    private func poll(_ active: ActiveSignIn) async {
        while !Task.isCancelled {
            do {
                let status = try await roster.providerSignInStatus(active.provider.id, session: active.start.session, wait: .seconds(20))
                if status != .pending {
                    await settle(status, for: active)
                    return
                }
                if case .signIn(let now) = step, now == active { notice = nil }
            } catch is CancellationError {
                return
            } catch {
                if case .signIn(let now) = step, now == active {
                    notice = Notice(text: sanitized(problemText(error)))
                }
            }
            try? await Task.sleep(for: active.start.pollEvery)
        }
    }

    private func settle(_ status: SignInStatus, for active: ActiveSignIn) async {
        guard case .signIn(let now) = step, now == active else { return }
        switch status {
        case .pending:
            break
        case .approved(let model):
            await roster.providerSignInApproved(provider: active.provider.id, model: model, session: active.start.session)
            guard case .signIn(let now) = step, now == active else { return }
            clearSecrets()
            go(to: .connected(active.provider, checked: true))
        case .failed, .expired, .cancelled:
            // Over on the gateway's side, a cancel or a sign-in let go of included: polling
            // has stopped, so the step says so rather than sitting on waiting.
            roster.forgetProviderSignIn(session: active.start.session)
            var finished = active
            finished.failed = true
            step = .signIn(finished)
            if let said = status.unfinished { notice = Notice(text: sanitized(said)) }
        }
    }

    private func isKey(_ provider: SetupProvider) -> Bool {
        if case .key = provider.way { return true }
        return false
    }

    private func clearSecrets() {
        key = ""
        code = ""
    }

    private func goBackToList(from provider: SetupProvider) {
        if isKey(provider) { key = "" }
        go(to: .list)
    }

    private func backToProviders(_ active: ActiveSignIn) {
        code = ""
        // Asked once more first, so an approval already given in the browser is taken up,
        // and said as connected if nothing else was chosen meanwhile.
        go(to: .list)
        chosen = active.provider.id
        let left = moves
        Task {
            guard await roster.leaveProviderSignIn(provider: active.provider.id, session: active.start.session),
                  moves == left, chosen == active.provider.id, !isBusy
            else { return }
            clearSecrets()
            go(to: .connected(active.provider, checked: true))
        }
    }

    private func go(to next: Step) {
        if case .key = step, case .key = next {} else if case .key = step { key = "" }
        if case .signIn = step, case .signIn = next {} else if case .signIn = step { code = "" }
        step = next
        moves += 1
        notice = nil
        switch next {
        case .list: focus = nil
        case .key: focus = .key
        case .signIn(let active):
            if case .pastedCode = active.start { focus = .code } else { focus = nil }
        case .connected: focus = nil
        }
    }
}

/// Whether the step has gone, read by a sign-in that answers after it.
@MainActor private final class Presence {
    var gone = false
}
