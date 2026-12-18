import HermesBotCore
import HermesBotUI
import SwiftUI

/// The local native connection uses one-use tickets and a changing loopback port.
/// Never reuse that port or a credential. Help set up a separate Webapp address.
struct PrivateAccessView: View {
    let roster: RosterModel
    @State private var address = ""
    @State private var copied: String?
    @Environment(\.colorScheme) private var scheme

    // Accept only a canonical Tailscale IPv4 address, never shell input or a wildcard.
    static func privateIP(_ input: String) -> String? {
        let ip = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "100",
              let second = UInt8(parts[1]), (64...127).contains(second),
              parts.allSatisfy({ UInt8($0).map { String($0) } == String($0) }) else { return nil }
        return ip
    }

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect your iPhone").font(.system(size: 17, weight: .semibold))
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Join a private network").fontWeight(.medium)
                Text("Connect this Mac and your iPhone to the same Tailscale network. Enter this Mac’s Tailscale IPv4 address to get the setup command.").foregroundStyle(theme.secondaryText)
                Link(destination: URL(string: "https://tailscale.com/download")!) {
                    HStack(spacing: 4) {
                        Text("Get Tailscale")
                        Image(systemName: "arrow.up.right").font(.caption)
                    }.foregroundStyle(theme.unread)
                }
                TextField("100.x.x.x", text: $address).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("This Mac’s Tailscale IPv4 address")
                if !address.isEmpty && Self.privateIP(address) == nil {
                    Text("Use the four numbers shown for this Mac in Tailscale.").foregroundStyle(theme.secondaryText)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("2. Set up the Hermes Webapp").fontWeight(.medium)
                Text("In Terminal, create a password only if you don’t have a Webapp login yet.").foregroundStyle(theme.secondaryText)
                command("hermes webapp password --username admin", theme)
                if let ip = Self.privateIP(address) {
                    Text("Run this to move the Webapp to that private address.").foregroundStyle(theme.secondaryText)
                    command("hermes webapp --host " + ip, theme)
                    Text("If asked, finish active work before restarting Hermes.").foregroundStyle(theme.secondaryText)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("3. Sign in on your iPhone").fontWeight(.medium)
                if let ip = Self.privateIP(address) {
                    Text("Keep this Mac awake. Use this address if Hermes uses the default port.").foregroundStyle(theme.secondaryText)
                    command("http://" + ip + ":9120", theme)
                } else {
                    Text("Keep this Mac awake. Enter the private address and port shown by Hermes.").foregroundStyle(theme.secondaryText)
                }
            }
            NearbySharing(roster: roster, address: nil)
        }
        .font(.system(size: 13))
        .foregroundStyle(theme.text)
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 380)
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = nil
        }
    }

    private func command(_ value: String, _ theme: Theme) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: value).font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
                copied = value
            } label: {
                Image(systemName: copied == value ? "checkmark" : "doc.on.doc")
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(copied == value ? "Copied" : "Copy")
                .help(copied == value ? "Copied" : "Copy")
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 6)
        .background(theme.codeBlock, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(theme.bubbleEdge).allowsHitTesting(false))
    }
}
