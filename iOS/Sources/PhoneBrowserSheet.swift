import HermesBotCore
import HermesBotUI
import SwiftUI
import UIKit
import WebKit

/// Re-parents the live `WKWebView` for `key` into the visible sheet without reloading,
/// and returns it to the offscreen host container when dismissed.
private struct PhoneBrowserWebViewHost: UIViewRepresentable {
    let key: PhoneBrowserEngine.InstanceKey

    final class ContainerView: UIView {
        var attachedKey: PhoneBrowserEngine.InstanceKey?
    }

    func makeUIView(context: Context) -> ContainerView {
        let view = ContainerView()
        view.backgroundColor = .systemBackground
        PhoneBrowserEngine.shared.attachToSheet(key: key, container: view)
        view.attachedKey = key
        return view
    }

    func updateUIView(_ uiView: ContainerView, context: Context) {
        if uiView.attachedKey != key {
            if let old = uiView.attachedKey {
                PhoneBrowserEngine.shared.detachFromSheet(key: old)
            }
            PhoneBrowserEngine.shared.attachToSheet(key: key, container: uiView)
            uiView.attachedKey = key
        }
    }

    static func dismantleUIView(_ uiView: ContainerView, coordinator: ()) {
        if let key = uiView.attachedKey {
            PhoneBrowserEngine.shared.detachFromSheet(key: key)
            uiView.attachedKey = nil
        }
    }
}

/// Native iOS Watch & Take Control sheet for the live in-app `WKWebView` (`hermie_phone_browser`).
/// Supports full native touch, pinch-to-zoom, keyboard, and iOS Password AutoFill / Face ID.
struct PhoneBrowserSheet: View {
    let key: PhoneBrowserEngine.InstanceKey
    @Environment(\.colorScheme) private var scheme
    @State private var handedBackExplicitly = false

    private var engine: PhoneBrowserEngine { PhoneBrowserEngine.shared }
    private var summary: PhoneBrowserEngine.SessionSummary? { engine.summary(forKey: key) }
    private var webView: WKWebView? { engine.webView(forKey: key) }

    var body: some View {
        let theme = Theme(scheme)
        NavigationStack {
            VStack(spacing: 0) {
                if let prompt = summary?.takeoverPrompt, !prompt.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "person.badge.key.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.unread)
                        Text(prompt)
                            .font(.system(size: 13))
                            .foregroundStyle(theme.text)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(theme.bubble)
                    Divider()
                }
                PhoneBrowserWebViewHost(key: key)
                    .ignoresSafeArea(.container, edges: .bottom)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        webView?.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(summary?.canGoBack != true)
                    .accessibilityLabel("Back")

                    Button {
                        webView?.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Reload")
                }
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 4) {
                        if summary?.isSecure == true {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(theme.secondaryText)
                        }
                        Text(summary?.domain ?? "\(Device.name) Browser")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.text)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        handedBackExplicitly = true
                        engine.handBackControl(forKey: key, cancelled: false)
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onDisappear {
            if !handedBackExplicitly {
                // Swiping down cancels takeover rather than falsely reporting completion.
                engine.handBackControl(forKey: key, cancelled: true)
            }
        }
    }
}

/// Quiet inline status card shown in chat while a bot has an active in-app iPhone/iPad browser session.
struct PhoneBrowserPill: View {
    let summary: PhoneBrowserEngine.SessionSummary
    let theme: Theme

    private var engine: PhoneBrowserEngine { PhoneBrowserEngine.shared }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(theme.unread.opacity(0.14))
                    .frame(width: 28, height: 28)
                if summary.isBusy {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: summary.takeoverPrompt != nil ? "person.badge.key.fill" : "iphone.gen3")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.unread)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(summary.domain)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.head)
                Text(summary.takeoverPrompt ?? summary.statusText)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(summary.takeoverPrompt != nil ? "Open" : "Take Control") {
                engine.openSheet(forKey: summary.key, userControl: true)
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .tint(theme.unread)
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            if !summary.isBusy && summary.takeoverPrompt == nil {
                Button {
                    engine.closeSession(key: summary.key)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(Device.name) browser")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(theme.bubbleEdge, lineWidth: 0.5)
        )
    }
}
