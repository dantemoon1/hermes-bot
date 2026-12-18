import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// One-time, non-nagging opt-in sheet for iPhone and iPad.
///
/// Dismissal has a single owner: buttons call `model.answerPrompt(share:)` directly (which closes
/// the sheet via `isShowingPrompt = false`), and interactive swipe-down routes through
/// `model.dismissPromptIfUnanswered()` on the sheet binding so accepting or receiving a synced
/// decision can never be overwritten by a decline.
struct TelemetryPromptSheet: View {
    let model: TelemetryModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(theme.unread)
                            .accessibilityHidden(true)
                        Text(TelemetryCopy.promptTitle)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(theme.text)
                    }

                    Text(TelemetryCopy.promptBody)
                        .font(.subheadline)
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(TelemetryCopy.promptPrivacyNote)
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    Link(TelemetryCopy.privacyPolicyLabel, destination: Telemetry.privacyPolicyURL)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(theme.unread)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 26)
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)

            HStack(spacing: 12) {
                Button {
                    model.answerPrompt(share: false)
                } label: {
                    Text(TelemetryCopy.declineButton)
                        .font(.body.weight(.medium))
                        .foregroundStyle(theme.text)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(theme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                }
                .buttonStyle(.plain)

                Button {
                    model.answerPrompt(share: true)
                } label: {
                    Text(TelemetryCopy.acceptButton)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.canvas)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(theme.text, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .background(theme.canvas.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// On-demand preview of the last 200 scrubbed app/gateway events before copying or sharing.
struct DiagnosticsSheet: View {
    let snapshot: DiagnosticsSnapshot
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let theme = Theme(scheme)
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("URLs, addresses, tokens, and chat content are removed. Review the text below before copying or sharing—nothing is sent automatically.")
                    .font(.footnote)
                    .foregroundStyle(theme.secondaryText)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                ScrollView {
                    Text(snapshot.report)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(theme.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .background(theme.bubble, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
                .padding(.horizontal, 16)

                HStack(spacing: 12) {
                    Button {
                        // Local-only pasteboard keeps diagnostics on this device unless explicitly shared.
                        UIPasteboard.general.setItems(
                            [[UTType.utf8PlainText.identifier: snapshot.report]],
                            options: [.localOnly: true]
                        )
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(theme.text)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(theme.raised, in: Capsule())
                            .overlay(Capsule().strokeBorder(theme.hairline))
                    }
                    .buttonStyle(.plain)

                    ShareLink(item: snapshot.report) {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.canvas)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(theme.text, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .background(theme.canvas.ignoresSafeArea())
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
