import AppIntents
import HermesBotUI
import SwiftUI

struct QuickAccessRow: View {
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: "mic").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Talk from anywhere")
                    Text(QuickAccessGuide.phone ? "Action Button, Lock Screen, Siri" : "Control Center, Siri & Shortcuts")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16).padding(.vertical, 13).contentShape(Rectangle())
        }
        .buttonStyle(DetailsRowStyle())
    }
}

struct QuickAccessTip: View {
    let recipient: ShareRecipient
    let open: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 12) {
                    Image(systemName: "mic.fill")
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Talk to \(recipient.name) from anywhere").font(.subheadline.weight(.semibold))
                        Text(QuickAccessGuide.phone ? "Set up the Action Button or Lock Screen" : "Set up Control Center or Siri")
                            .font(.footnote).foregroundStyle(Theme(scheme).text.opacity(0.78))
                    }
                    Spacer(minLength: 0)
                }
                .multilineTextAlignment(.leading).padding(.leading, 16).padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Opens the quick access guide")
            Button(action: close) {
                Image(systemName: "xmark").font(.subheadline.weight(.medium))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Dismiss tip")
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}

struct QuickAccessGuide: View {
    static let seenKey = "quickAccessGuideSeen"
    static var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    let recipient: ShareRecipient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @AppStorage(Self.seenKey) private var seen = false
    private var theme: Theme { Theme(scheme) }
    private var name: String { recipient.name }

    private enum Route { case action, lock, center, siri }
    @State private var expanded: Route? = QuickAccessGuide.phone ? .action : .center
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    VStack(spacing: 7) {
                        ShareFace(recipient: recipient)
                        Text("Talk to \(name)").font(.title2.bold())
                        Text("Start a voice message from anywhere.\nReview it before you send.")
                            .font(.subheadline).foregroundStyle(theme.text.opacity(0.75))
                    }
                    .multilineTextAlignment(.center).padding(.bottom, 12)

                    if Self.phone {
                        card(.action, "Action Button", symbol: "iphone.gen3") {
                            step(1, "In **Settings**, open **Action Button** and swipe to **Controls**.")
                            step(2, "Tap **Choose a Control** and search for **Hermie**.")
                            choose
                            Text("Press and hold the Action Button to record.")
                                .font(.footnote).foregroundStyle(theme.text.opacity(0.75))
                        }
                        card(.lock, "Lock Screen", symbol: "lock") {
                            step(1, "Touch and hold the Lock Screen. Tap **Customize**, then **Lock Screen**.")
                            step(2, "Tap **−** on a corner button, then **+**. Search for **Hermie**.")
                            choose
                        }
                    }
                    card(.center, "Control Center", symbol: "switch.2") {
                        step(1, "Swipe down from the top right and tap **+**.")
                        step(2, "Tap **Add a Control** and search for **Hermie**.")
                        choose
                    }
                    card(.siri, "Siri & Shortcuts", symbol: "waveform") {
                        Text("“Siri, talk to \(name) in Hermie.”").font(.headline)
                        Text("You can also use **Talk to Bot** in your own shortcuts.")
                        ShortcutsLink()
                    }

                    Text("Choose **Open Bot** instead to open the chat without recording.")
                        .font(.footnote).foregroundStyle(theme.text.opacity(0.7)).multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.top, 6)
                }
                .padding(.horizontal, 18).padding(.bottom, 26)
            }
            .background(theme.canvas)
            .navigationTitle("Quick access").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.tint(theme.text) }
            }
        }
        .onAppear { seen = true }
    }

    private var choose: some View {
        step(3, "Select **Talk to Bot**, tap **Choose**, then pick \(name).")
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: String(number))
                .font(.caption.bold()).frame(minWidth: 23, minHeight: 23)
                .background(theme.canvas, in: Circle())
            Text(text).lineSpacing(2)
        }
        .accessibilityElement(children: .combine)
    }

    private func card(_ route: Route, _ title: String, symbol: String, @ViewBuilder content: () -> some View) -> some View {
        let open = route == expanded
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { expanded = open ? nil : route }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: symbol).frame(width: 23)
                    Text(title).font(.body.weight(.medium))
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down").rotationEffect(.degrees(open ? 180 : 0))
                        .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                }
                .frame(minHeight: 54).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open {
                VStack(alignment: .leading, spacing: 12) { content() }
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2).padding(.bottom, 17)
            }
        }
        .padding(.horizontal, 16)
        .background(theme.bubble, in: .rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
    }
}
