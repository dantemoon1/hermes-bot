import SwiftUI

/// A login for the browser vault to save, checked before it can leave the field. It goes only
/// into the answer for the gateway that asked: it is never stored, logged or shown again.
public enum VaultLoginValidation {
    /// The identifier as Hermes takes it: trimmed, and never empty.
    public static func identifier(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Both are needed: a trimmed identifier, and a password kept exactly as typed.
    public static func isValid(identifier: String, password: String) -> Bool {
        !self.identifier(identifier).isEmpty && !password.isEmpty
    }
}

/// A one-time code for a site, checked before it can leave the field. It goes only into the
/// answer, and is never stored, logged or shown again.
public enum VaultCodeValidation {
    /// The longest code Hermes takes.
    public static let limit = 64

    /// A code as Hermes takes it: trimmed, 1 to 64 characters, with no control characters.
    public static func isValid(_ code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...limit).contains(trimmed.count)
            && !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// What the field keeps as it is typed or pasted: no control characters, at most the
    /// longest code. Spaces inside a code are kept, since some are shown with them.
    public static func clean(_ code: String) -> String {
        let kept = code.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(kept.prefix(limit)))
    }
}

/// A login the browser vault will save for a site. The values are cleared the moment they are
/// used, cancelled, or the app goes to the background.
public struct VaultSaveLoginSheet: View {
    public let origin: String
    public let site: String
    public let onSubmit: (String, String) -> Void
    public let onCancel: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var identifier = ""
    @State private var password = ""

    public init(origin: String, site: String,
                onSubmit: @escaping (String, String) -> Void, onCancel: @escaping () -> Void) {
        self.origin = origin
        self.site = site
        self.onSubmit = onSubmit
        self.onCancel = onCancel
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: site).font(.body.weight(.medium))
                        Text(verbatim: origin).font(.subheadline).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    TextField("Email, phone or username", text: $identifier)
                        #if os(iOS)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    SecureField("Password", text: $password)
                        #if os(iOS)
                        .textContentType(.password)
                        #endif
                } footer: {
                    Text(verbatim: "Saved encrypted in Hermes for \(origin).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Sign in")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button { submit() } label: {
                    Text("Save & sign in").fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(valid ? Color(white: 1) : .secondary)
                        .background(valid ? Color.blue : Color.secondary.opacity(0.15), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!valid)
                .padding(.horizontal, 20).padding(.vertical, 10)
                .background(.regularMaterial)
            }
        }
        #if os(macOS)
        .frame(width: 400, height: 380)
        #endif
        .privacySensitive()
        .onChange(of: phase) { _, phase in
            if phase == .background { clear() }
        }
        .onDisappear { clear() }
    }

    private var valid: Bool { VaultLoginValidation.isValid(identifier: identifier, password: password) }

    private func submit() {
        guard valid else { return }
        let user = VaultLoginValidation.identifier(identifier)
        let secret = password
        clear()
        onSubmit(user, secret)
    }

    private func cancel() {
        clear()
        onCancel()
        dismiss()
    }

    private func clear() {
        identifier = ""
        password = ""
    }
}

/// A one-time code a site has just sent. The value is cleared the moment it is used, cancelled,
/// or the app goes to the background.
public struct VaultCodeSheet: View {
    public let site: String
    public let hint: String
    public let onSubmit: (String) -> Void
    public let onCancel: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var code = ""

    public init(site: String, hint: String,
                onSubmit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.site = site
        self.hint = hint
        self.onSubmit = onSubmit
        self.onCancel = onCancel
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: site).font(.body.weight(.medium))
                        if !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(verbatim: hint).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    TextField("Code", text: $code)
                        #if os(iOS)
                        .textContentType(.oneTimeCode)
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                } footer: {
                    Text(verbatim: "Sent directly to \(site). Never stored.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Verification code")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button { submit() } label: {
                    Text("Continue").fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(valid ? Color(white: 1) : .secondary)
                        .background(valid ? Color.blue : Color.secondary.opacity(0.15), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!valid)
                .padding(.horizontal, 20).padding(.vertical, 10)
                .background(.regularMaterial)
            }
        }
        #if os(macOS)
        .frame(width: 400, height: 320)
        #endif
        .privacySensitive()
        .onChange(of: code) { _, value in
            let clean = VaultCodeValidation.clean(value)
            if clean != value { code = clean }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { code = "" }
        }
        .onDisappear { code = "" }
    }

    private var valid: Bool { VaultCodeValidation.isValid(code) }

    private func submit() {
        guard valid else { return }
        let value = code.trimmingCharacters(in: .whitespacesAndNewlines)
        code = ""
        onSubmit(value)
    }

    private func cancel() {
        code = ""
        onCancel()
        dismiss()
    }
}
