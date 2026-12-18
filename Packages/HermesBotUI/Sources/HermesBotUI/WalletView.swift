import HermesKit
import SwiftUI

/// The version of one saved item a review was priced against. Only the pinned
/// card and address matter: adding or editing another item must not stale it.
public struct WalletItemPin: Equatable, Sendable {
    public let id: String
    public let version: String

    public init(id: String, version: String) {
        self.id = id
        self.version = version
    }
}

/// What the host said when the person tapped Place order: go ahead, the saved card or
/// address changed since the review, or the host could not be asked.
public enum WalletAuthorizeResult: Equatable, Sendable {
    case proceed, stale, unavailable
}

/// A sheet captures one destination. No prompt or checkout values can supply a route.
@MainActor public struct WalletAccess: Identifiable {
    public let id = UUID()
    let recipient: String
    let choosing: Bool
    let current: [String]
    let expectedRevision: String?
    let expectedItemVersions: [WalletKind: WalletItemPin]
    let request: @MainActor (WalletRequest) async throws -> WalletSnapshot
    let choose: @MainActor (WalletItem, String) -> Bool
    /// Sealed, address-only read. Absent until the caller can serve it.
    let addressDetail: (@MainActor (String) async throws -> WalletAddressDetail)?
    /// Spends the host's one-time grant for the reviewed order. Absent when the order
    /// carries no grant this app may spend.
    public let authorize: (@MainActor () async -> WalletAuthorizeResult)?
    public let revoke: (@MainActor () async -> Void)?

    public init(recipient: String, choosing: Bool, current: [String] = [], expectedRevision: String? = nil,
                expectedItemVersions: [WalletKind: WalletItemPin] = [:],
                request: @escaping @MainActor (WalletRequest) async throws -> WalletSnapshot,
                choose: @escaping @MainActor (WalletItem, String) -> Bool,
                addressDetail: (@MainActor (String) async throws -> WalletAddressDetail)? = nil,
                authorize: (@MainActor () async -> WalletAuthorizeResult)? = nil,
                revoke: (@MainActor () async -> Void)? = nil) {
        self.recipient = recipient
        self.choosing = choosing
        self.current = current
        self.expectedRevision = expectedRevision
        self.expectedItemVersions = expectedItemVersions
        self.request = request
        self.choose = choose
        self.addressDetail = addressDetail
        self.authorize = authorize
        self.revoke = revoke
    }

    /// A quote stays valid while its pinned card and address are unchanged. With
    /// no pins (an older gateway) it falls back to the whole-wallet revision.
    public func stillMatches(_ snapshot: WalletSnapshot) -> Bool {
        if !expectedItemVersions.isEmpty {
            return expectedItemVersions.allSatisfy { kind, pin in
                guard let item = snapshot.items.first(where: { $0.id == pin.id }) else { return false }
                return item.kind == kind && item.version == pin.version
            }
        }
        if let expectedRevision { return snapshot.revision == expectedRevision }
        return true
    }
}

extension WalletKind {
    var title: String { self == .card ? "Payment cards" : "Shipping addresses" }
    var symbol: String { self == .card ? "creditcard" : "shippingbox" }
    var add: String { self == .card ? "Add card" : "Add shipping address" }
}

public struct WalletButton: View {
    let access: WalletAccess
    let kind: WalletKind?
    @State private var opened: WalletAccess?

    public init(access: WalletAccess, kind: WalletKind? = nil) {
        self.access = access
        self.kind = kind
    }

    public var body: some View {
        Button { opened = access } label: {
            HStack(spacing: 12) {
                Image(systemName: kind?.symbol ?? "wallet.bifold").frame(width: 24)
                Text(kind?.title ?? "Cards and shipping")
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(item: $opened) { access in WalletSheet(access: access, kind: kind) }
    }
}

struct WalletSheetChrome: Equatable, Sendable {
    let title: String
    let dismissTitle: String
    let isCancellation: Bool
    let showsOrderOnlyFooter: Bool

    init(choosing: Bool, kind: WalletKind?) {
        if choosing {
            switch kind {
            case .address: title = "Ship to"
            case .card: title = "Pay with"
            case nil: title = "Cards and shipping"
            }
            dismissTitle = "Cancel"
            isCancellation = true
            showsOrderOnlyFooter = true
        } else {
            switch kind {
            case .card: title = "Cards"
            case .address: title = "Shipping addresses"
            case nil: title = "Cards and shipping"
            }
            dismissTitle = "Done"
            isCancellation = false
            showsOrderOnlyFooter = false
        }
    }

    static func opensAddressOnTap(choosing: Bool, section: WalletKind, hasAddressDetail: Bool) -> Bool {
        !choosing && section == .address && hasAddressDetail
    }
}

struct WalletSheet: View {
    let access: WalletAccess
    let kind: WalletKind?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var snapshot: WalletSnapshot?
    @State private var busy = false
    @State private var problem: String?
    @State private var edit: WalletEdit?
    @State private var removal: WalletItem?
    @State private var detail: WalletItem?

    private var chrome: WalletSheetChrome {
        WalletSheetChrome(choosing: access.choosing, kind: kind)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let snapshot {
                    Form {
                        if let problem { Text(problem).font(.callout) }
                        ForEach(WalletKind.allCases, id: \.self) { section in
                            if kind == nil || kind == section { group(section, snapshot) }
                        }
                    }
                    .formStyle(.grouped)
                } else if let problem {
                    ContentUnavailableView {
                        Label("Wallet unavailable", systemImage: "wallet.bifold")
                    } description: {
                        Text(problem)
                    } actions: {
                        Button("Try again") { Task { await load() } }
                    }
                } else { ProgressView("Opening wallet…") }
            }
            .disabled(busy)
            .navigationTitle(chrome.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: chrome.isCancellation ? .cancellationAction : .confirmationAction) {
                    Button(chrome.dismissTitle) { dismiss() }.disabled(busy)
                }
            }
            .navigationDestination(item: $edit) { edit in
                WalletForm(edit: edit, recipient: access.recipient, busy: busy, problem: problem) { request in
                    await save(request, edit: edit)
                }
            }
            .navigationDestination(item: $detail) { item in
                if let addressDetail = access.addressDetail {
                    WalletAddressView(item: item, load: addressDetail)
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 548)
        #endif
        .tint(.primary)
        .privacySensitive()
        .interactiveDismissDisabled(busy)
        .task { await load() }
        .onChange(of: phase) { _, phase in
            if phase == .background { edit = nil; detail = nil; snapshot = nil; dismiss() }
        }
        .alert("Remove from Hermes?", isPresented: Binding(get: { removal != nil },
            set: { if !$0 { removal = nil } }), presenting: removal) { item in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { mutate("remove", item) }
        } message: { item in Text(verbatim: item.label + " · " + item.summary) }
    }

    private func group(_ section: WalletKind, _ snapshot: WalletSnapshot) -> some View {
        let items = snapshot.items.filter { $0.kind == section }
        let selected = WalletSelection.current(in: items, review: access.current)
        return Section {
            ForEach(items) { item in
                HStack(spacing: 10) {
                    if access.choosing {
                        Button { select(item, revision: snapshot.revision) } label: {
                            row(item, selected: selected == item.id).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    } else if WalletSheetChrome.opensAddressOnTap(choosing: access.choosing, section: section, hasAddressDetail: access.addressDetail != nil) {
                        Button { detail = item } label: {
                            row(item).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    } else { row(item) }
                    Menu {
                        if section == .address, access.addressDetail != nil {
                            Button("View details", systemImage: "doc.text.magnifyingglass") { detail = item }
                        }
                        if !item.isDefault { Button("Make default") { mutate("default", item) } }
                        Button("Rename", systemImage: "pencil") { open(section, item: item, rename: true) }
                        Button(section == .card ? "Replace card" : "Replace address") { open(section, item: item) }
                        Button("Remove", systemImage: "trash", role: .destructive) { removal = item }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.borderless).accessibilityLabel("Manage " + item.label)
                }
            }
            Button { open(section) } label: {
                Label(section.add, systemImage: "plus").frame(minHeight: 40)
            }
        } header: {
            if kind == nil { Text(section.title) }
        } footer: {
            if chrome.showsOrderOnlyFooter && !items.isEmpty {
                Text("Applies to this order only.").font(.footnote).foregroundStyle(.secondary)
            }
            if kind != nil || section == .address {
                Label(access.recipient, systemImage: "lock")
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 4)
            }
        }
    }

    private func row(_ item: WalletItem, selected: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.kind.symbol).font(.title3)
                .frame(width: 42, height: 36).background(.quaternary, in: .rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.label).font(.body.weight(.medium))
                let summary = item.kind == .card
                    ? ReplyPresentation.maskedPayment(item.summary) : item.summary
                Text(verbatim: summary + (item.isDefault ? " · Default" : ""))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if selected {
                Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(.blue)
                    .accessibilityLabel("Selected for this order")
            }
        }.padding(.vertical, 5)
    }

    private func open(_ kind: WalletKind, item: WalletItem? = nil, rename: Bool = false) {
        guard let snapshot else { return }
        problem = nil
        edit = WalletEdit(kind: kind, item: item, rename: rename, revision: snapshot.revision,
                          first: !snapshot.items.contains { $0.kind == kind })
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do { snapshot = try await access.request(.init(op: "list")) }
        catch { problem = "Check your connection and make sure the Hermie wallet is enabled on " + access.recipient + "." }
    }

    private func select(_ item: WalletItem, revision: String) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let fresh = try await access.request(.init(op: "list"))
                snapshot = fresh
                guard fresh.revision == revision, fresh.items.contains(item) else {
                    problem = "Your wallet changed. Choose again."
                    return
                }
                if access.choose(item, revision) { dismiss() }
                else { problem = "This request is no longer active. Ask for a new review." }
            } catch { problem = "Couldn’t check this choice. Try again." }
        }
    }

    private func mutate(_ op: String, _ item: WalletItem) {
        guard !busy, let snapshot else { return }
        Task { await save(.init(op: op, revision: snapshot.revision, id: item.id, kind: item.kind)) }
    }

    private func save(_ request: WalletRequest, edit current: WalletEdit? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        do {
            let before = snapshot?.items ?? []
            let fresh = try await access.request(request)
            snapshot = fresh
            edit = nil
            if access.choosing, let current, current.item == nil,
               let added = fresh.items.first(where: { item in !before.contains(where: { $0.id == item.id }) }),
               access.choose(added, fresh.revision) { dismiss() }
        } catch WalletError.invalid {
            problem = "Check the details and try again."
        } catch {
            // The write may have succeeded. Reload before another edit.
            edit = nil
            snapshot = nil
            problem = "Reopen your wallet to check the latest changes."
        }
    }
}

struct WalletAddressView: View {
    let item: WalletItem
    let load: @MainActor (String) async throws -> WalletAddressDetail
    @Environment(\.scenePhase) private var phase
    @State private var address: WalletAddressDetail?
    @State private var problem: String?
    @State private var busy = false

    private var contact: [String] {
        guard let address else { return [] }
        return ["email", "phone"].compactMap { address.fields[$0] }.filter { !$0.isEmpty }
    }

    var body: some View {
        Form {
            if address != nil {
                Section {
                    line("recipient", bold: true)
                    line("line1")
                    line("line2")
                    locality
                    line("country")
                }
                if !contact.isEmpty {
                    Section { ForEach(contact.indices, id: \.self) { Text(verbatim: contact[$0]) } }
                }
            } else if let problem {
                ContentUnavailableView {
                    Label("Details unavailable", systemImage: "shippingbox")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Try again") { Task { await open() } }
                }
            } else {
                ProgressView("Opening address…")
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
        .privacySensitive()
        .navigationTitle(item.label)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await open() }
        .onChange(of: phase) { _, phase in
            if phase == .background { address = nil; problem = nil }
        }
    }

    @ViewBuilder private func line(_ key: String, bold: Bool = false) -> some View {
        if let value = address?.fields[key], !value.isEmpty {
            Text(verbatim: value).fontWeight(bold ? .semibold : .regular)
        }
    }

    @ViewBuilder private var locality: some View {
        let parts = ["city", "region", "postal"].compactMap { address?.fields[$0] }.filter { !$0.isEmpty }
        if !parts.isEmpty { Text(verbatim: parts.joined(separator: ", ")) }
    }

    private func open() async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do { address = try await load(item.id) }
        catch { address = nil; problem = "Reopen your wallet to check this address." }
    }
}

/// Mirrors the vault's optional contact rules. An empty value is always fine.
enum WalletAddressValidation {
    static func hint(email: String, phone: String) -> String? {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !email.isEmpty && !validEmail(email) { return "Check the email address." }
        let phone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        if !phone.isEmpty && !validPhone(phone) { return "Check the phone number." }
        return nil
    }

    static func validEmail(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128, !value.contains(where: \.isWhitespace),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty }
    }

    static func validPhone(_ value: String) -> Bool {
        let allowed = Set("0123456789 +-().".unicodeScalars)
        return !value.isEmpty && value.count <= 32 && value.filter(\.isNumber).count >= 7
            && value.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
    }
}

/// A 3–4 digit card security code, checked before it can leave the field. It is
/// never stored, logged, or sent anywhere but the merchant that asked for it.
public enum CheckoutCVCValidation {
    public static func isValid(_ code: String) -> Bool {
        (3...4).contains(code.count) && code.unicodeScalars.allSatisfy {
            $0.isASCII && CharacterSet.decimalDigits.contains($0)
        }
    }

    /// Keep only ASCII digits, at most four, as the field is typed or pasted into.
    public static func digits(_ code: String) -> String {
        String(code.filter { $0.isASCII && $0.isNumber }.prefix(4))
    }
}

/// One-time security code entry. The value is cleared the moment it is used,
/// cancelled, hidden from the field or backgrounded.
public struct CheckoutCVCSheet: View {
    public let merchantOrigin: String
    public let cardLabel: String
    public let cardSummary: String
    public let onSubmit: (String) -> Void
    public let onCancel: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var code = ""

    public init(merchantOrigin: String, cardLabel: String, cardSummary: String,
                onSubmit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.merchantOrigin = merchantOrigin
        self.cardLabel = cardLabel
        self.cardSummary = cardSummary
        self.onSubmit = onSubmit
        self.onCancel = onCancel
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: cardLabel).font(.body.weight(.medium))
                        Text(verbatim: cardSummary).font(.subheadline).foregroundStyle(.secondary)
                    }
                    SecureField("Security code", text: $code)
                        #if os(iOS)
                        .textContentType(.creditCardSecurityCode).keyboardType(.numberPad)
                        #endif
                } footer: {
                    Text("Never stored. Sent directly to " + merchantOrigin + ".")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Confirm payment")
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
            let clean = CheckoutCVCValidation.digits(value)
            if clean != value { code = clean }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { code = "" }
        }
        .onDisappear { code = "" }
    }

    private var valid: Bool { CheckoutCVCValidation.isValid(code) }

    private func submit() {
        guard valid else { return }
        let value = code
        code = ""
        onSubmit(value)
    }

    private func cancel() {
        code = ""
        onCancel()
        dismiss()
    }
}

private struct WalletEdit: Hashable {
    let kind: WalletKind
    let item: WalletItem?
    let rename: Bool
    let revision: String
    let first: Bool
    private let id = UUID()
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private struct WalletForm: View {
    let edit: WalletEdit
    let recipient: String
    let busy: Bool
    let problem: String?
    let save: (WalletRequest) async -> Void
    @State private var label = ""
    @State private var fields: [String: String] = [:]
    @State private var makeDefault = false
    @Environment(\.scenePhase) private var phase

    private var card: Bool { edit.kind == .card }
    private var validation: String? {
        if label.count > 64 || label.filter(\.isNumber).count >= 12 { return "Use a short nickname without a card number." }
        guard !edit.rename else { return nil }
        if card {
            let digits = fields["number"] ?? ""
            if !digits.isEmpty && !WalletSelection.validNumber(digits) { return "Check the card number." }
            let expiry = fields["expiry"] ?? ""
            if !expiry.isEmpty && !WalletSelection.validExpiry(expiry) { return "Enter a current expiry in MM/YY format." }
            let cvc = (fields["cvc"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !cvc.isEmpty && !CheckoutCVCValidation.isValid(cvc) {
                return "Enter a 3 or 4 digit security code, or leave it blank."
            }
            return nil
        }
        return WalletAddressValidation.hint(email: fields["email"] ?? "", phone: fields["phone"] ?? "")
    }

    private var ready: Bool {
        let required = card ? ["name", "number", "expiry", "postal"] : ["recipient", "line1", "city", "country", "postal"]
        return validation == nil && !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (edit.rename || required.allSatisfy { !(fields[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    var body: some View {
        Form {
            Section {
                TextField(card ? "Label, e.g. Personal" : "Label, e.g. Home", text: $label)
                if !edit.rename {
                    if card { payment } else { shipping }
                }
            } footer: {
                if let hint = validation {
                    Text(hint).font(.footnote).foregroundStyle(.secondary)
                } else if edit.first {
                    Text(card ? "Your first card becomes your default." : "Your first address becomes your default.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !edit.first && edit.item?.isDefault != true && !edit.rename {
                Toggle("Make default", isOn: $makeDefault).tint(.accentColor)
            }
        }
        .formStyle(.grouped)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let problem { Text(problem).font(.footnote) }
                Button {
                    let values = fields.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    let request = WalletRequest(op: "save", revision: edit.revision, id: edit.item?.id,
                        kind: edit.kind, label: label.trimmingCharacters(in: .whitespacesAndNewlines),
                        makeDefault: makeDefault, fields: edit.rename ? nil : values)
                    Task { await save(request) }
                } label: {
                    HStack {
                        if busy { ProgressView().controlSize(.small) }
                        Text("Save to Hermes").fontWeight(.semibold)
                    }.frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(ready ? Color(white: 1) : .secondary)
                    .background(ready ? Color.blue : Color.secondary.opacity(0.15), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain).disabled(!ready)
                Label(recipient, systemImage: "lock").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.regularMaterial)
        }
        .autocorrectionDisabled()
        .disabled(busy)
        .navigationBarBackButtonHidden(busy)
        .navigationTitle(edit.rename ? "Rename" : edit.item == nil ? edit.kind.add : card ? "Replace card" : "Replace address")
        .onAppear { label = edit.item?.label ?? "" }
        .onDisappear { fields.removeAll() }
        .onChange(of: phase) { _, phase in if phase == .background { fields.removeAll() } }
    }

    private func field(_ key: String) -> Binding<String> {
        Binding(get: { fields[key] ?? "" }, set: { fields[key] = $0 })
    }

    @ViewBuilder private var payment: some View {
        SecureField("Card number", text: field("number"))
            #if os(iOS)
            .textContentType(.creditCardNumber).keyboardType(.numberPad)
            #endif
        TextField("Expiry (MM/YY)", text: field("expiry"))
            #if os(iOS)
            .textContentType(.creditCardExpiration).keyboardType(.numbersAndPunctuation)
            #endif
        SecureField("Security code (optional)", text: Binding(
            get: { fields["cvc"] ?? "" },
            set: { fields["cvc"] = CheckoutCVCValidation.digits($0) }
        ))
            #if os(iOS)
            .textContentType(.creditCardSecurityCode).keyboardType(.numberPad)
            #endif
        TextField("Name on card", text: field("name"))
            #if os(iOS)
            .textContentType(.creditCardName)
            #endif
        TextField("Billing postal code", text: field("postal"))
            #if os(iOS)
            .textContentType(.postalCode)
            #endif
    }

    @ViewBuilder private var shipping: some View {
        TextField("Recipient", text: field("recipient"))
            #if os(iOS)
            .textContentType(.name)
            #endif
        TextField("Street address", text: field("line1"))
            #if os(iOS)
            .textContentType(.streetAddressLine1)
            #endif
        TextField("Apt, suite or unit (optional)", text: field("line2"))
            #if os(iOS)
            .textContentType(.streetAddressLine2)
            #endif
        TextField("City", text: field("city"))
            #if os(iOS)
            .textContentType(.addressCity)
            #endif
        TextField("State or region (optional)", text: field("region"))
            #if os(iOS)
            .textContentType(.addressState)
            #endif
        TextField("Postal code", text: field("postal"))
            #if os(iOS)
            .textContentType(.postalCode)
            #endif
        TextField("Country", text: field("country"))
            #if os(iOS)
            .textContentType(.countryName)
            #endif
        TextField("Email (optional)", text: field("email"))
            #if os(iOS)
            .textContentType(.emailAddress).keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
            #endif
        TextField("Phone (optional)", text: field("phone"))
            #if os(iOS)
            .textContentType(.telephoneNumber).keyboardType(.phonePad)
            #endif
    }
}
