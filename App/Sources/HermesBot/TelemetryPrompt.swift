import AppKit
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// One-time, non-nagging opt-in card floating at the chat's top right, matching `StarPromptCard`.
struct TelemetryPromptCard: View {
    static let width: CGFloat = 340

    let model: TelemetryModel
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.unread)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(TelemetryCopy.promptTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.text)
                    Text(TelemetryCopy.promptBody)
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(TelemetryCopy.promptPrivacyNote)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                WhenHovered { isHovered in
                    Button { openURL(Telemetry.privacyPolicyURL) } label: {
                        Text(TelemetryCopy.privacyPolicyLabel)
                            .font(.system(size: 12))
                            .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                    }
                }
                .buttonStyle(.plain)
                .help("Opens hermiebot.com/privacy in your browser")
                Spacer(minLength: 0)
                button(TelemetryCopy.declineButton, filled: false, theme) {
                    model.answerPrompt(share: false)
                }
                button(TelemetryCopy.macAcceptButton, filled: true, theme) {
                    model.answerPrompt(share: true)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(width: Self.width)
        .background(theme.control, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 8, y: 2)
        .accessibilityElement(children: .contain)
    }

    private func button(_ title: String, filled: Bool, _ theme: Theme, action: @escaping () -> Void) -> some View {
        WhenHovered { isHovered in
            Button(action: action) {
                Text(title)
                    .font(.system(size: 13, weight: filled ? .medium : .regular))
                    .foregroundStyle(filled ? theme.text : theme.secondaryText)
                    .padding(.horizontal, 14)
                    .frame(height: 30)
                    .background(filled ? (isHovered ? theme.raisedHover : theme.chosen) : theme.hover.opacity(isHovered ? 1 : 0), in: Capsule())
                    .overlay(Capsule().strokeBorder(filled ? theme.hairline : .clear))
                    .contentShape(Capsule())
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

/// Reviewable preview of the last 200 scrubbed app/gateway events before copying or sharing.
struct DiagnosticsSheet: View {
    let snapshot: DiagnosticsSnapshot
    let close: () -> Void
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Diagnostics")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.text)
                    Text("URLs, addresses, tokens, and chat content are removed. Nothing is sent automatically.")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                }
                Spacer(minLength: 12)
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
            }

            ScrollView {
                Text(snapshot.report)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(theme.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .frame(minHeight: 260, maxHeight: 340)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))

            HStack(spacing: 10) {
                ShareLink(item: snapshot.report) {
                    Label("Share…", systemImage: "square.and.arrow.up")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(theme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                }
                .buttonStyle(.plain)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snapshot.report, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(theme.chosen, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                }
                .buttonStyle(.plain)

                Spacer()

                Button("Done", action: close)
                    .buttonStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
            }
        }
        .padding(20)
        .frame(width: 560)
        .background(theme.canvas)
    }
}
