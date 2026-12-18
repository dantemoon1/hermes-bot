import HermesBotCore
import HermesBotUI
import SwiftUI

struct YourMac: View {
    let link: MacLink
    let sample: Bool
    @State private var refreshing = false

    var body: some View {
        Form {
            Section {
                if sample {
                    LabeledContent("Mac", value: "Sample Mac · Connected")
                } else if !link.onlineMacs.isEmpty {
                    ForEach(link.onlineMacs) { mac in
                        LabeledContent {
                            Text(mac.fullAccess ? "Full access" : "Connected")
                                .foregroundStyle(.secondary)
                        } label: {
                            Label(mac.name, systemImage: "desktopcomputer")
                        }
                    }
                } else if !link.available {
                    Text(link.hasScope
                         ? "Update the device plugin on your server to reach your Mac."
                         : "Connect to your Hermes server to reach your Mac.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("No Mac connected right now.")
                        .foregroundStyle(.secondary)
                }
                if !sample, link.hasScope {
                    Button {
                        refreshing = true
                        Task {
                            await link.refreshStatus()
                            refreshing = false
                        }
                    } label: {
                        if refreshing {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Checking…")
                            }
                        } else {
                            Text("Check Again")
                        }
                    }
                    .disabled(refreshing)
                }
            } footer: {
                Text(link.hasOnlineMac
                     ? "Bots reach your Mac automatically while Hermie is running on an awake Mac."
                     : "Open Hermie on your Mac on the same server to connect automatically.")
            }
            Section {
                Label("Check my messages about dinner", systemImage: "message")
                    .textSelection(.enabled)
                Label("Run the tests in my project", systemImage: "terminal")
                    .textSelection(.enabled)
            } header: { Text("Try in any chat") } footer: {
                Text("Commands and file edits require Full access on your Mac.")
            }
        }
        .navigationTitle("Your Mac").navigationBarTitleDisplayMode(.inline)
        .task { if !sample { await link.refreshStatus() } }
    }
}
