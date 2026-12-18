import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// The first thing a new person sees. It offers the servers their other devices connect to;
/// failing that it asks where Hermes is, then asks that server what
/// it takes, so the person is only ever asked for what is needed. The Mac's setup, less
/// what only a Mac has (Hermes on this Mac, installing it, Hermes's own app's servers).
struct ConnectScreen: View {
    let roster: RosterModel
    @State private var step = Step.address
    @State private var nearby = NearbySearch()
    @State private var selectedNearby: NearbyServer?
    @State private var wantsList = true
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var chosen: SyncedOffer.ID?
    /// The person picked a row themselves.
    @State private var hasChosenRow = false
    /// A server the person has asked to take out of iCloud, until they confirm it.
    @State private var removing: SyncedGateway?
    /// The person has done something here, so the screen no longer moves or connects by itself.
    @State private var hasActed = false
    /// The address and username the screen filled in itself.
    @State private var filledIn = (address: "", username: "")
    /// Servers this screen connected to by itself and did not get into, so it does not go on
    /// trying.
    @State private var triedUnasked: Set<String> = []
    @State private var address = ""
    @State private var token = ""
    @State private var username = ""
    @State private var password = ""
    @State private var notice: Notice?
    @State private var isBusy = false
    @State private var helpFor = TokenHelp.docker
    @State private var copied = 0
    @State private var showsCopied = false
    @State private var isScanning = false
    @State private var guide: ConnectionGuide.Page?
    @State private var scanAfterGuide = false
    @State private var tryingHermie = false
    @State private var diagnosticsSnapshot: DiagnosticsSnapshot?
    /// The name the Mac had for the gateway, given to it here once connected.
    @State private var nameOnceConnected: String?
    @FocusState private var focus: Field?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Field { case address, token, username, password }

    private enum Step: Equatable {
        /// Servers the person's other devices connect to, to pick from.
        case saved
        case address
        case password(GatewayProbe.Found)
        case token(GatewayProbe.Found)
        /// The server signs in only in ways this app does not have yet.
        case unsupported(GatewayProbe.Found)
    }

    private static let noticeID = "notice"

    private struct Notice: Equatable {
        var text: String
        var offersHelp = false
    }

    /// Where the command that prints the token is run.
    private enum TokenHelp: String, CaseIterable {
        case docker = "Docker"
        case installed = "Mac or Linux"

        var command: String {
            switch self {
            case .docker: "docker exec hermes printenv HERMES_DASHBOARD_SESSION_TOKEN"
            case .installed: "grep HERMES_DASHBOARD_SESSION_TOKEN ~/.hermes/.env"
            }
        }

        var note: String {
            switch self {
            case .docker: "Run it in a terminal on the server itself, not inside the container. If your container isn't called hermes, use its name."
            case .installed: "The token is what follows the equals sign."
            }
        }
    }

    var body: some View {
        let theme = Theme(scheme)
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) {
                    BotAvatar(.main, size: 72, isWorking: isBusy)
                        .padding(.top, 32)
                    Text(title)
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .foregroundStyle(theme.text)
                        .padding(.top, 20)
                    subtitle(theme)
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.top, 6)

                    Group {
                        switch step {
                        case .saved: serverList(theme)
                        case .address: addressCard(theme)
                        case .password: passwordCard(theme)
                        case .token: tokenCard(theme)
                        case .unsupported(let found): unsupportedCard(found, theme)
                        }
                    }
                    .padding(.top, 28)

                    Button(action: act) { Text(buttonTitle) }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(!canAct)
                        .padding(.top, 20)

                    if notice != nil || roster.setupNotice != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            if let notice {
                                Label(notice.text, systemImage: "exclamationmark.circle")
                                if notice.offersHelp {
                                    Button { showGuide(.reach) } label: {
                                        ConnectionGuide.helpLabel.foregroundStyle(theme.text)
                                    }
                                    .disabled(isBusy)
                                }
                            } else if let left = roster.setupNotice {
                                Text(left)
                            }
                            Button(TelemetryCopy.shareDiagnosticsTitle) {
                                diagnosticsSnapshot = TelemetryModel.shared.makeDiagnosticsSnapshot()
                            }
                            .foregroundStyle(theme.unread)
                            .disabled(isBusy)
                        }
                        .font(.subheadline)
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 16)
                        .id(Self.noticeID)
                    }

                    if step == .address && !isSigningInAgain {
                        discovery(theme).disabled(isBusy)
                    }

                    if !otherWays.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(otherWays, id: \.title) { way in
                                Button {
                                    hasActed = true
                                    way.go()
                                } label: {
                                    Text(way.title).frame(minHeight: 44).contentShape(Rectangle())
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 15))
                        .foregroundStyle(theme.text)
                        .padding(.top, 8)
                        .disabled(isBusy)
                    }

                    if (step == .address || step == .saved) && !isSigningInAgain {
                        Button {
                            hasActed = true
                            focus = nil
                            tryingHermie = true
                        } label: {
                            HStack(spacing: 10) {
                                SampleFaces()
                                Text("Try Hermie").font(.body.weight(.medium))
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 48)
                            .padding(.horizontal, 17)
                            .background(theme.bubble, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Explore a sample trip without a server.")
                        .disabled(isBusy)
                        .padding(.top, 24)
                    }

                    // Under the button, so the keyboard never covers the way on.
                    if case .token = step {
                        tokenHelp(theme)
                            .padding(.top, 22)
                    }
                }
                .frame(maxWidth: 400)
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            // Clear of the keyboard, which is up for most of them.
            .task(id: notice) {
                guard notice != nil else { return }
                // Until the caret is back in the field and the keyboard with it.
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .default) { scroll.scrollTo(Self.noticeID, anchor: .bottom) }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(theme.canvas.ignoresSafeArea())
        .onAppear {
            settle()
            // Leave the keyboard down until the person chooses how to start.
            if let asked = roster.signInAsked {
                askSignIn(asked.found, username: asked.username, notice: nil)
                roster.signInTaken()
            }
            #if DEBUG
            // For trying pairing where there is no camera: `-pairingCode <text>` at launch.
            if let text = UserDefaults.standard.string(forKey: "pairingCode"), let code = PairingCode(text: text) { paired(code) }
            #endif
        }
        .task(id: shouldBrowse) { await nearby.browse(while: shouldBrowse) }
        .onChange(of: nearby.offers) { settle() }
        .onChange(of: focus) {
            if focus == .address { hasActed = true; wantsList = false }
        }
        .onChange(of: roster.syncedOffers) { settle() }
        .onChange(of: [address, username, token, password]) {
            if [address, username, token, password] != [filledIn.address, filledIn.username, "", ""] { hasActed = true }
        }
        .fullScreenCover(isPresented: $tryingHermie) { TryHermie(fromSetup: true) }
        // Pause discovery while the sample is on screen. A server may come into reach later.
        .task(id: tryingHermie) {
            guard !tryingHermie else { return }
            while !Task.isCancelled {
                if !isBusy { await roster.lookForSynced() }
                guard !Task.isCancelled else { return }
                takeSynced()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .alert("Remove \(removing?.label ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { server in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { Task { await roster.removeSynced(server) } }
        } message: { _ in
            Text("It will be removed from iCloud. Devices already connected will stay connected.")
        }
        .sheet(item: $guide, onDismiss: {
            if scanAfterGuide {
                scanAfterGuide = false
                isScanning = true
            }
        }) { page in
            ConnectionGuide(page: page, scan: PairingScanner.isOffered ? {
                scanAfterGuide = true
                guide = nil
            } : nil)
        }
        .sheet(isPresented: $isScanning) { PairingScanner { paired($0) } }
        .sheet(item: $diagnosticsSnapshot) { snapshot in DiagnosticsSheet(snapshot: snapshot) }
        .task(id: copied) {
            guard copied > 0 else { return }
            showsCopied = true
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { showsCopied = false }
        }
    }

    private func showGuide(_ page: ConnectionGuide.Page) {
        hasActed = true
        focus = nil
        guide = page
    }

    // MARK: What each step says

    private var title: String {
        switch step {
        case .saved, .address: "Connect Hermie"
        case .password, .token, .unsupported: "Sign in to Hermes"
        }
    }

    @ViewBuilder
    private func subtitle(_ theme: Theme) -> some View {
        switch step {
        case .saved: Text(roster.syncedOffers.isEmpty ? "Choose a nearby server." : "Choose a Hermes server.")
        case .address: Text("Enter your Hermes server address.")
        case .password(let found), .token(let found), .unsupported(let found):
            HStack(spacing: 6) {
                // In full, with how it is reached and any path: this is where the token goes.
                Text(found.endpoint.baseURL.absoluteString)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Change") { leave(to: roster.syncedOffers.isEmpty ? .address : .saved) }
                    .buttonStyle(.plain)
                    .underline()
                    .disabled(isBusy)
            }
        }
    }

    private var buttonTitle: String {
        switch step {
        case .saved where selectedNearby != nil: isBusy ? "Checking…" : "Continue"
        case .saved, .token: isBusy ? "Connecting…" : "Connect"
        case .password: isBusy ? "Signing In…" : "Sign In"
        case .address: isBusy ? "Checking…" : "Continue"
        case .unsupported: "Use Another Address"
        }
    }

    private var canAct: Bool {
        guard !isBusy else { return false }
        switch step {
        case .saved where selectedNearby != nil: return servers.contains { $0 == selectedNearby }
        case .saved: return roster.syncedOffers.contains { $0.id == chosen }
        case .address: return !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .token: return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .password: return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
        case .unsupported: return true
        }
    }

    /// The quiet ways elsewhere: for a server that takes either, the other is one tap away.
    private var otherWays: [(title: String, go: () -> Void)] {
        var ways: [(title: String, go: () -> Void)] = []
        switch step {
        case .saved: ways.append(("Connect to another server…", { wantsList = false; leave(to: .address) }))
        case .password(let found): if found.takesToken == true { ways.append(("Use an access token instead", { go(to: .token(found)) })) }
        case .token(let found): if found.passwordProvider != nil { ways.append(("Use a username and password instead", { go(to: .password(found)) })) }
        case .address:
            if PairingScanner.isOffered { ways.append(("Scan a code from your Mac", { isScanning = true })) }
            if !isSigningInAgain { ways.append(("Set up on a Mac", { showGuide(.mac) })) }
            if !roster.syncedOffers.isEmpty && servers.isEmpty { ways.append(("Back to the list", { leave(to: .saved) })) }
        case .unsupported: break
        }
        if isSigningInAgain { ways.append(("Cancel", { roster.cancelSignInAgain() })) }
        return ways
    }

    // MARK: The steps

    private var shouldBrowse: Bool {
        nearby.requested && (step == .address || step == .saved) && scene != .background &&
            !tryingHermie && !isScanning && guide == nil && !isSigningInAgain
    }

    private var suggestions: [NearbyServer] {
        NearbyServer.choices(nearby.offers, excluding: Set(roster.syncedOffers.flatMap(\.addresses).compactMap { GatewayEndpoint($0) }))
    }

    private var servers: [NearbyServer] { suggestions.filter { $0.endpoint != nil } }

    @ViewBuilder private func discovery(_ theme: Theme) -> some View {
        VStack(spacing: 0) {
            if !servers.isEmpty {
                Button { focus = nil; leave(to: .saved) } label: { searchLabel("Show nearby servers") }
            } else if let mac = suggestions.first {
                setupHint(mac, theme)
            } else if !nearby.requested {
                Button {
                    focus = nil
                    hasActed = true
                    wantsList = true
                    nearby.start()
                } label: { searchLabel("Find nearby servers") }
            } else if nearby.state == .denied {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: { searchLabel("Allow local network access in Settings") }
            } else if nearby.state == .failed {
                Button { showGuide(.reach) } label: { searchLabel("Couldn’t search nearby. Get help") }
            } else if nearby.state == .searching {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking nearby…") }
                    .foregroundStyle(theme.secondaryText)
            } else if nearby.state == .listening {
                Text("No nearby servers found.").foregroundStyle(theme.secondaryText)
            }
        }
        .font(.system(size: 15))
        .buttonStyle(.plain)
        .foregroundStyle(theme.text)
        .frame(minHeight: 44)
        .padding(.top, 8)
    }

    private func setupHint(_ mac: NearbyServer, _ theme: Theme) -> some View {
        Button { showGuide(.reach) } label: {
            HStack(spacing: 12) {
                Image(systemName: "laptopcomputer")
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: mac.name).fontWeight(.medium)
                    Text("Finish setup on this Mac").font(.subheadline).foregroundStyle(theme.secondaryText)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(theme.secondaryText)
            }
            .padding(14).background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }

    private func searchLabel(_ title: String) -> some View {
        Text(title).frame(minHeight: 44).contentShape(Rectangle())
    }

    private func serverList(_ theme: Theme) -> some View {
        let saved = roster.syncedOffers
        let nearby = servers
        let mixed = !saved.isEmpty && !nearby.isEmpty
        return VStack(alignment: .leading, spacing: 18) {
            if !saved.isEmpty {
                serverSection(mixed ? "In iCloud" : nil, theme) {
                    ForEach(saved) { offer in
                        serverRow(offer.gateway.label, detail: offer.detail, theme: theme,
                                  selected: selectedNearby == nil && chosen == offer.id) {
                            selectedNearby = nil
                            chosen = offer.id
                        }
                        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 10))
                        .contextMenu {
                            Button(role: .destructive) {
                                hasActed = true
                                removing = offer.gateway
                            } label: {
                                Label { Text("Remove") } icon: { Image.destructive("trash") }
                            }
                        }
                    }
                }
            }
            if !nearby.isEmpty {
                serverSection(mixed ? "Nearby" : nil, theme) {
                    ForEach(nearby) { server in
                        serverRow(server.name, detail: server.id, theme: theme, selected: selectedNearby == server) {
                            chosen = nil
                            selectedNearby = server
                        }
                    }
                }
            }
            if let mac = suggestions.first(where: { $0.endpoint == nil }) { setupHint(mac, theme) }
        }.disabled(isBusy)
    }

    private func serverSection(_ title: String?, _ theme: Theme, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title).font(.subheadline).foregroundStyle(theme.secondaryText).padding(.leading, 12)
            }
            card(theme) { VStack(spacing: 0) { rows() }.padding(4) }
        }
    }

    private func serverRow(_ name: String, detail: String, theme: Theme, selected: Bool,
                           choose: @escaping () -> Void) -> some View {
        Button {
            hasChosenRow = true
            hasActed = true
            notice = nil
            choose()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: name).font(.body.weight(.medium)).lineLimit(1)
                    Text(verbatim: detail).font(.subheadline).foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if selected { Image(systemName: "checkmark").font(.subheadline.bold()) }
            }
            .foregroundStyle(theme.text)
            .padding(.horizontal, 12).padding(.vertical, 10).frame(minHeight: 60)
            .background(theme.chosen.opacity(selected ? 1 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func addressCard(_ theme: Theme) -> some View {
        VStack(spacing: 10) {
            card(theme) {
                field("Address", theme) {
                    TextField("nas.local or 192.168.1.20", text: Binding(
                        get: { address }, set: { address = $0; notice = nil }
                    ))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.continue)
                        .focused($focus, equals: .address)
                        .onSubmit(act)
                        .disabled(isBusy)
                }
            }
            Text("Use the address of your Hermes Webapp.")
                .font(.system(size: 14))
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }

    private func passwordCard(_ theme: Theme) -> some View {
        VStack(spacing: 10) {
            card(theme) {
                VStack(spacing: 0) {
                    field("Username", theme) {
                        TextField("Username", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.next)
                            .focused($focus, equals: .username)
                            .onSubmit { focus = .password }
                            .disabled(isBusy)
                    }
                    Rectangle().fill(theme.hairline).frame(height: 1)
                    field("Password", theme) {
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                            .submitLabel(.go)
                            .focused($focus, equals: .password)
                            .onSubmit(act)
                            .disabled(isBusy)
                    }
                }
            }
            Text(keepsPassword ? "The ones you use for Hermes's dashboard. Saved in iCloud Keychain for your other devices."
                : "The ones you use for Hermes's dashboard. Your password is sent to this server once and isn't kept.")
                .font(.system(size: 14))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tokenCard(_ theme: Theme) -> some View {
        card(theme) {
            field("Token", theme) {
                SecureField("Paste access token", text: $token)
                    .submitLabel(.go)
                    .focused($focus, equals: .token)
                    .onSubmit(act)
                    .disabled(isBusy)
            }
        }
    }

    /// Where to find the token, with a command to copy: nobody should have to know what a
    /// session token is to get past this.
    private func tokenHelp(_ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Run this where Hermes is installed, then paste what it prints.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    ForEach(TokenHelp.allCases, id: \.self) { help in
                        Button(help.rawValue) { helpFor = help }
                            .buttonStyle(.plain)
                            .foregroundStyle(helpFor == help ? theme.text : theme.secondaryText)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(theme.raised.opacity(helpFor == help ? 1 : 0), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.hairline.opacity(helpFor == help ? 1 : 0)))
                            .accessibilityAddTraits(helpFor == help ? .isSelected : [])
                    }
                }
                HStack(alignment: .top, spacing: 8) {
                    Text(helpFor.command)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(theme.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(showsCopied ? "Copied" : "Copy") {
                        UIPasteboard.general.string = helpFor.command
                        copied += 1
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.text)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(theme.raised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.hairline))
                }
                .padding(10)
                .background(theme.codeBlock, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
                Text(helpFor.note + " If it prints nothing, the token isn't kept that way on this server: ask whoever set it up.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 14))
            .foregroundStyle(theme.secondaryText)
            .padding(.horizontal, 4)
        }
    }

    private func unsupportedCard(_ found: GatewayProbe.Found, _ theme: Theme) -> some View {
        let ways = found.signInWays.isEmpty ? "a way Hermie doesn't have yet" : found.signInWays.formatted(.list(type: .or))
        return Text("This server signs in with \(ways), and not with a token. Hermie can't sign in that way yet.")
            .font(.system(size: 15))
            .foregroundStyle(theme.text)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(maxWidth: .infinity)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.bubbleEdge))
    }

    private func card(_ theme: Theme, @ViewBuilder content: () -> some View) -> some View {
        content()
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 14))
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

    // MARK: What it does

    /// Keeps the screen in step with what is in iCloud: it opens on the list when there is
    /// one, keeps a choice that is still there, and leaves the list when it empties.
    private func settle() {
        guard !isBusy else { return }
        let offers = roster.syncedOffers
        if !hasChosenRow { chosen = offers.first?.id }
        else if !offers.contains(where: { $0.id == chosen }) { chosen = nil }
        if let selectedNearby, !servers.contains(selectedNearby) {
            self.selectedNearby = nil
            if hasChosenRow { chosen = nil }
        }
        if selectedNearby == nil && offers.isEmpty && !hasChosenRow { selectedNearby = servers.first }
        if !hasChosenRow && !offers.isEmpty { selectedNearby = nil }
        switch step {
        case .saved:
            if offers.isEmpty && servers.isEmpty {
                step = .address
                hasChosenRow = false
            }
        case .address:
            if !offers.isEmpty, !hasActed, !isScanning, focus == nil { go(to: .saved) }
            else if !servers.isEmpty, wantsList, focus == nil, address.isEmpty, notice == nil {
                go(to: .saved)
            }
        case .password, .token, .unsupported: break
        }
    }

    /// Signing in again to the gateway in use, which can be backed out of.
    private var isSigningInAgain: Bool { roster.signInAsked?.again == true }

    /// The password will be in iCloud Keychain, not only sent.
    private var keepsPassword: Bool {
        if case .password(let found) = step { return roster.keepsPassword(for: found) }
        return false
    }

    /// Asks for what a known server needs: its password, or otherwise what else it takes.
    private func askSignIn(_ found: GatewayProbe.Found, username: String?, notice said: String?) {
        address = found.endpoint.baseURL.absoluteString
        filledIn = (address, username ?? "")
        if let username {
            go(to: .password(found))
            self.username = username
            focus = username.isEmpty ? .username : .password
        } else {
            go(to: found.takesToken == false ? .unsupported(found) : .token(found))
        }
        notice = said.map { Notice(text: $0) }
    }

    /// Nothing has been done here yet, so the screen may move on by itself: also from the
    /// password it opened on by itself, which may have been on its way.
    private var isUntouched: Bool {
        guard !isBusy, !hasActed, !isScanning, !isSigningInAgain else { return false }
        switch step {
        case .saved, .address, .password: return true
        case .token, .unsupported: return false
        }
    }

    /// Connects to a server of the person's that has come, or come into reach.
    private func takeSynced() {
        guard isUntouched, let server = roster.syncedToTake(after: triedUnasked) else { return }
        triedUnasked.insert(server.id)
        isBusy = true
        Task {
            roster.inviteDeviceSources = false
            _ = await roster.connect(toSynced: server)
            isBusy = false
            settle()
            // Back to the field, which was turned off meanwhile.
            try? await Task.sleep(for: .milliseconds(60))
            if case .password = step, focus == nil { focus = .password }
        }
    }

    /// A move the person asked for, between the list and the address.
    private func leave(to next: Step) {
        hasActed = true
        go(to: next)
    }

    private func go(to next: Step) {
        // A password or token is never left behind in a step that is no longer showing,
        // and a username belongs to the server it was typed for.
        if case .password = step { password = "" }
        if case .token = step { token = "" }
        if server(step) != server(next) { username = "" }
        step = next
        notice = nil
        switch next {
        case .saved: focus = nil
        case .address: focus = .address
        case .token: focus = .token
        case .password: focus = username.isEmpty ? .username : .password
        case .unsupported: focus = nil
        }
    }

    private func server(_ step: Step) -> GatewayEndpoint? {
        switch step {
        case .password(let found), .token(let found), .unsupported(let found): found.endpoint
        case .saved, .address: nil
        }
    }

    private func act() {
        guard canAct else { return }
        if step == .address { wantsList = false }
        hasActed = true
        if case .unsupported = step {
            go(to: .address)
            return
        }
        isBusy = true
        notice = nil
        Task {
            defer {
                isBusy = false
                // What is in iCloud may have changed while this was busy: the screen
                // catches up, and what went wrong is still said.
                let said = notice
                settle()
                if notice == nil { notice = said }
            }
            switch step {
            case .saved:
                if let selectedNearby, let endpoint = selectedNearby.endpoint {
                    guard shouldBrowse, selectedNearby.isCurrent() else {
                        notice = Notice(text: "That server is no longer nearby.", offersHelp: true)
                        return
                    }
                    let response = await GatewayProbe.look(atExactly: endpoint)
                    guard shouldBrowse, servers.contains(selectedNearby), selectedNearby.isCurrent() else {
                        notice = Notice(text: "That server is no longer nearby.", offersHelp: true)
                        return
                    }
                    guard case .found(let found) = response else {
                        Telemetry.shared.record(.setupCompleted(method: .nearby, outcome: .unreachable))
                        DiagnosticLog.shared.record(.setup, "nearby probe unreachable")
                        notice = Notice(text: "Hermes didn’t answer at \(endpoint.label).", offersHelp: true)
                        return
                    }
                    nameOnceConnected = nil
                    username = ""
                    token = ""
                    password = ""
                    askSignIn(found, username: found.passwordProvider == nil ? nil : "", notice: nil)
                    return
                }
                guard let offer = roster.syncedOffers.first(where: { $0.id == chosen }) else { return }
                roster.inviteDeviceSources = false
                switch await roster.connect(toSynced: offer.gateway) {
                case .connected:
                    let ver = await roster.currentGatewayVersionBucket()
                    Telemetry.shared.record(.setupCompleted(method: .icloud, outcome: .success, gatewayVersion: ver))
                    DiagnosticLog.shared.record(.setup, "icloud connect ok")
                case .asks(let found, let username, let said):
                    DiagnosticLog.shared.record(.setup, "icloud asks sign-in")
                    askSignIn(found, username: username, notice: said)
                case .failed(let why):
                    Telemetry.shared.record(.setupCompleted(method: .icloud, outcome: .unreachable))
                    DiagnosticLog.shared.record(.setup, "icloud connect failed")
                    notice = Notice(text: why, offersHelp: true)
                }
            case .address:
                await look(at: address)
            case .password(let found):
                roster.inviteDeviceSources = !isSigningInAgain
                if let failure = await roster.signIn(to: found, username: username, password: password) {
                    roster.inviteDeviceSources = false
                    Telemetry.shared.record(.setupCompleted(method: .manualPassword, outcome: failure.tokenRefused ? .authFailed : .unreachable))
                    DiagnosticLog.shared.record(.setup, "password sign-in failed")
                    notice = Notice(text: failure.text)
                    // Typed again, not corrected.
                    if failure.tokenRefused { password = "" }
                } else {
                    let ver = await roster.currentGatewayVersionBucket()
                    Telemetry.shared.record(.setupCompleted(method: .manualPassword, outcome: .success, gatewayVersion: ver))
                    DiagnosticLog.shared.record(.setup, "password sign-in ok")
                    password = ""
                    if let name = nameOnceConnected { roster.nameGateway(ifUnnamed: name) }
                }
            case .token(let found):
                roster.inviteDeviceSources = !isSigningInAgain
                if let failure = await roster.connect(address: found.endpoint.baseURL.absoluteString, token: token) {
                    roster.inviteDeviceSources = false
                    Telemetry.shared.record(.setupCompleted(method: .manualToken, outcome: failure.tokenRefused ? .authFailed : .unreachable))
                    DiagnosticLog.shared.record(.setup, "token connect failed")
                    notice = Notice(text: failure.tokenRefused ? "That token wasn't accepted. Check it and try again." : failure.text)
                } else {
                    let ver = await roster.currentGatewayVersionBucket()
                    Telemetry.shared.record(.setupCompleted(method: .manualToken, outcome: .success, gatewayVersion: ver))
                    DiagnosticLog.shared.record(.setup, "token connect ok")
                }
            case .unsupported:
                break
            }
        }
    }

    /// A code from the Mac was scanned: connect with its token, or go to the password for
    /// the username it names. The address is used exactly as the Mac has it.
    private func paired(_ code: PairingCode) {
        guard !isBusy, let endpoint = GatewayEndpoint(code.address) else { return }
        #if !DEBUG || !targetEnvironment(simulator)
        guard !code.isLoopbackOnly else {
            onlyOnComputer()
            return
        }
        #endif
        isBusy = true
        notice = nil
        address = code.address
        Task {
            defer { isBusy = false }
            switch code.way {
            case .token(let token):
                roster.inviteDeviceSources = !isSigningInAgain
                if let failure = await roster.connect(address: code.address, token: token) {
                    roster.inviteDeviceSources = false
                    Telemetry.shared.record(.setupCompleted(method: .qr, outcome: failure.tokenRefused ? .authFailed : .unreachable))
                    DiagnosticLog.shared.record(.setup, "qr connect failed")
                    notice = Notice(text: "Couldn't connect to \(endpoint.label). \(failure.text)", offersHelp: !failure.tokenRefused)
                } else {
                    let ver = await roster.currentGatewayVersionBucket()
                    Telemetry.shared.record(.setupCompleted(method: .qr, outcome: .success, gatewayVersion: ver))
                    DiagnosticLog.shared.record(.setup, "qr connect ok")
                    if let name = code.name {
                        roster.nameGateway(ifUnnamed: name)
                    }
                }
            case .password(let name):
                guard case .found(let found) = await GatewayProbe.look(atExactly: endpoint) else {
                    notice = Notice(text: "Couldn’t reach Hermes at \(endpoint.label).", offersHelp: true)
                    return
                }
                guard found.passwordProvider != nil else {
                    notice = Notice(text: "Hermes answered, but password sign-in isn’t available. Check the sign-in settings on your Mac.")
                    return
                }
                go(to: .password(found))
                username = name
                nameOnceConnected = code.name
                focus = .password
            }
        }
    }

    private func onlyOnComputer() {
        focus = nil
        notice = Notice(text: "Use the computer’s network address. This one only works on the computer itself.", offersHelp: true)
    }

    /// Asks the address what is there, and goes on to whatever that server needs.
    private func look(at typed: String) async {
        // A simulator can reach its host Mac without exposing a test gateway to the LAN.
        #if DEBUG && targetEnvironment(simulator)
        let testHost = UserDefaults.standard.bool(forKey: "HermieSetupFixture")
            && UserDefaults.standard.bool(forKey: "HermieLoopbackGateway")
            && GatewayEndpoint(typed)?.baseURL.host == "127.0.0.1"
        #else
        let testHost = false
        #endif
        if !testHost, let endpoint = GatewayEndpoint(typed), PairingCode.isLoopback(endpoint.baseURL.absoluteString) {
            onlyOnComputer()
            return
        }
        switch await GatewayProbe.look(at: typed) {
        case .badAddress:
            Telemetry.shared.record(.setupCompleted(method: .manualToken, outcome: .unreachable))
            DiagnosticLog.shared.record(.setup, "probe bad address")
            notice = Notice(text: "That doesn't look like a server address. Try something like nas.local or 192.168.1.20.")
        case .unreachable:
            Telemetry.shared.record(.setupCompleted(method: .manualToken, outcome: .unreachable))
            DiagnosticLog.shared.record(.setup, "probe unreachable")
            focus = nil
            notice = Notice(text: "Hermes didn’t answer. Check the address and make sure the computer is awake.", offersHelp: true)
        case .notHermes(let endpoint, _):
            Telemetry.shared.record(.setupCompleted(method: .manualToken, outcome: .unsupported))
            DiagnosticLog.shared.record(.setup, "probe not hermes")
            focus = nil
            notice = Notice(text: "The server at \(endpoint.label) answered, but Hermie couldn’t find Hermes there. Check the port in your Webapp address.", offersHelp: true)
        case .found(let found):
            token = ""
            password = ""
            if found.passwordProvider != nil {
                go(to: .password(found))
            } else if found.takesToken == false {
                Telemetry.shared.record(.setupCompleted(method: .manualToken, outcome: .unsupported))
                DiagnosticLog.shared.record(.setup, "probe unsupported auth")
                go(to: .unsupported(found))
            } else {
                go(to: .token(found))
            }
        }
    }
}
