import HermesBotCore
import HermesBotUI
import HermesKit
import Network
import SwiftUI

struct ConnectionGuide: View {
    enum Page: String, Identifiable {
        case mac = "Set up on a Mac"
        case reach = "Reach Hermes"
        var id: Self { self }
    }

    let page: Page
    var scan: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        NavigationStack {
            content(page)
                .navigationDestination(for: Page.self) { content($0) }
        }
        .tint(Theme(scheme).text)
    }

    private func content(_ current: Page) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if current == .mac {
                    step("macbook", "Get Hermie for Mac", "Open hermiebot.com on your Mac. Hermie can install Hermes and help you choose a model.") {
                        ShareLink(item: URL(string: "https://hermiebot.com/")!) {
                            Label("Share Mac link", systemImage: "square.and.arrow.up")
                        }.buttonStyle(.bordered).controlSize(.large)
                    }
                    step("qrcode", "Connect your devices", "In Hermie on your Mac, open Settings → Server. Choose Show Code to scan here, or How to Connect for setup. If you see Show nearby, choose it and tap Find nearby servers here.") {
                        if let scan {
                            Button(action: scan) { Label("Scan code", systemImage: "qrcode.viewfinder") }
                                .buttonStyle(.bordered).controlSize(.large)
                        }
                    }
                    step("network", "Before you head out", "Keep your Mac awake. To check cellular access, turn off Wi-Fi and tap Test connection in Hermie’s Settings.") {
                        NavigationLink(value: Page.reach) {
                            Self.helpLabel
                        }
                    }
                } else {
                    step("desktopcomputer", "Check the computer", "Make sure it’s awake and running Hermes. Check that you can open the Hermes Webapp there.")
                    step("wifi", "On the same Wi-Fi", "Use the address and port Hermes listens on, like mac.local:9120. Allow Hermie to use the local network in \(Device.name) Settings.")
                    step("lock", "Away from home", "Connect both devices to the same private network, such as Tailscale. Set up the Hermes Webapp with sign-in on its private address. Use that address in Hermie.")
                    step("macbook", "Using Hermie on Mac?", "Open Settings → Pair with iPhone on your Mac for a code or private setup instructions.")
                }
            }
            .frame(maxWidth: 440, alignment: .leading)
            .padding(.horizontal, 24).padding(.vertical, 28)
            .frame(maxWidth: .infinity)
        }
        .background(Theme(scheme).canvas)
        .navigationTitle(current.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
        }
    }

    static var helpLabel: some View {
        HStack(spacing: 5) {
            Text("How to reach Hermes")
            Image(systemName: "chevron.right").font(.caption.bold()).accessibilityHidden(true)
        }
        .font(.subheadline.weight(.semibold))
        .frame(minHeight: 44).contentShape(Rectangle())
    }

    private func step<Actions: View>(_ icon: String, _ title: String, _ note: String,
                                     @ViewBuilder actions: () -> Actions = { EmptyView() }) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title3).frame(width: 26, height: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Text(note).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                actions()
            }
        }
    }
}

/// Only present while Settings is open. A network change invalidates the
/// previous result and never causes an automatic retry.
struct ConnectionTestRow: View {
    let roster: RosterModel
    @State private var path: NWPath?
    @State private var request: UUID?
    @State private var result: GatewayReachability?
    @State private var help = false
    @Environment(\.scenePhase) private var scene

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if roster.phase == .loaded {
                Button {
                    result = nil
                    request = UUID()
                } label: {
                    HStack {
                        Text(request == nil ? "Test connection" : "Checking…")
                        Spacer()
                        if request != nil { ProgressView() }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(request != nil)
                if let result { outcome(result).font(.subheadline) }
            } else if case .failed = roster.phase {
                guide
            }
        }
        .sheet(isPresented: $help) { ConnectionGuide(page: .reach) }
        .task(id: request) {
            guard let current = request else { return }
            let reply = await roster.checkReachability()
            guard !Task.isCancelled, current == request else { return }
            result = reply
            request = nil
        }
        .onChange(of: roster.connectionID) { reset() }
        .onChange(of: scene) { if scene == .background { reset() } }
        .task {
            for await next in NWPathMonitor() {
                guard !Task.isCancelled else { return }
                if let path, path != next { reset() }
                path = next
            }
        }
    }

    private func reset() {
        request = nil
        result = nil
    }

    @ViewBuilder private func outcome(_ result: GatewayReachability) -> some View {
        switch result {
        case .answered(let cellular):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "checkmark.circle").accessibilityHidden(true)
                Text(cellular ? "Hermes answered on cellular." : "Hermes answered on this network.")
            }
            if !cellular, path?.usesInterfaceType(.wifi) == true {
                Text("Turn off Wi-Fi and test again to check cellular access.").foregroundStyle(.secondary)
            }
        case .differentServer:
            Text("A different Hermes server answered at this address.")
        case .unavailable, .unreachable:
            Text(result == .unavailable ? "The server answered, but the Hermes Webapp may be offline." : "Hermes didn’t answer on this network.")
                .foregroundStyle(.secondary)
            guide
        }
    }

    private var guide: some View {
        Button { help = true } label: {
            ConnectionGuide.helpLabel
        }.buttonStyle(.borderless)
    }
}

/// A transient outage doesn't replace the chat, its draft or the last good cards.
struct ConnectionNotice: View {
    let roster: RosterModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if roster.phase == .loaded, let issue = roster.connectionIssue {
            HStack(spacing: 8) {
                if issue == .reconnecting {
                    ProgressView().controlSize(.small)
                    Text("Reconnecting…")
                } else {
                    Image(systemName: "wifi.exclamationmark").accessibilityHidden(true)
                    Text("Can’t reach Hermes")
                    Button("Try Again") { Task { await roster.retryConnection() } }
                        .fontWeight(.semibold).frame(minHeight: 44)
                        .foregroundStyle(Theme(scheme).text)
                }
            }
            .font(.subheadline).foregroundStyle(Theme(scheme).secondaryText)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Theme(scheme).canvas)
        }
    }
}
