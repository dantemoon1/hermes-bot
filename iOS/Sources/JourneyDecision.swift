#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import HermesBotUI
import SwiftUI

struct SampleFare: Decodable, Equatable {
    let offer, merchant, traveler, itinerary, seat, terms, method, currency: String
    let fare, taxes, fees, total: Int
    let session: String
    let expires: Int
    var revision: Int? = nil
    var isDuffel: Bool { merchant == "Duffel Airways" }

    // Reconstruct the approval from the displayed values. Never sign a payload
    // supplied by a tool or from the browser. Each UTF-8 field has its own boundary.
    func approvalData(task: String, viewer: UUID) throws -> Data {
        guard valid, !task.isEmpty,
              Double(expires) > Date.now.timeIntervalSince1970 else { throw CancellationError() }
        let purpose = isDuffel ? "Hermie.DuffelSandbox.book.v1" : "Hermie.Northstar.book.v1"
        var fields = [purpose, "default", session, viewer.uuidString, task, offer,
                      String(expires), merchant, traveler, itinerary, seat, terms, method, currency,
                      String(fare), String(taxes), String(fees), String(total)]
        if let revision { fields.append(String(revision)) }
        let message = fields.map { Data($0.utf8).base64EncodedString() }.joined(separator: ".")
        return Data(message.utf8)
    }

    var valid: Bool {
        [session, offer, merchant, traveler, itinerary, seat, terms, method].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        && (isDuffel ? DuffelFlight(self) != nil : merchant == "Northstar")
        && (revision ?? 1) > 0 && expires > 0 && currency == "USD" && (1...100_000_000).contains(total)
        && [fare, taxes, fees].allSatisfy { (0...total).contains($0) } && fare + taxes + fees == total
    }

    func price(_ cents: Int, itemized: Bool = false) -> String {
        (Decimal(cents) / 100).formatted(.currency(code: currency).precision(.fractionLength(itemized || cents % 100 != 0 ? 2 : 0)))
    }
}

// The disposable seller pins this process's public key before starting Hermes.
// No private bytes leave memory. Restarting the simulator requires a fresh pairing.
enum SampleOwner {
    static let key = Curve25519.Signing.PrivateKey()

    static func exportPublicKey() throws {
        try key.publicKey.rawRepresentation.write(
            to: URL.cachesDirectory.appending(path: "northstar-owner.pub"), options: .atomic)
    }
}

/// Only the predetermined fictional challenge is accepted. No input value can be
/// sent as a gateway action, stored in the transcript, or typed into the agent's tab.
struct JourneyDecision: View {
    let stage: WatchFixture.Stage
    let duffel: Bool
    let fare: SampleFare?
    let receipt: String?
    let busy: Bool
    let theme: Theme
    let updated: Bool
    let act: (String) -> Void
    @State private var code = ""
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "airplane").font(.headline).accessibilityHidden(true)
                    .frame(width: 36, height: 36).background(theme.raised, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(duffel ? "Duffel Airways" : "Northstar").font(.headline)
                    Text(duffel ? "Sandbox · No charge" : "Sample booking").font(.caption).foregroundStyle(theme.secondaryText)
                }
                Spacer()
                if stage == .review && updated {
                    Text("Updated").font(.subheadline.weight(.medium))
                } else if stage == .confirmed {
                    Label("Booked", systemImage: "checkmark.circle.fill").font(.subheadline.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
            if duffel && (stage == .available || stage == .finding) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Seattle to Chicago").font(.headline)
                    Text("One way · Nonstop · 1 adult").font(.subheadline).foregroundStyle(theme.secondaryText)
                }
                if stage == .finding {
                    ProgressView(stage.title).frame(maxWidth: .infinity)
                } else {
                    primary("Find a test flight", "begin")
                }
            } else if stage == .available {
                Text("Seattle to Chicago").font(.title3.weight(.semibold))
                Text("Nonstop on January 8, arriving before noon with a carry-on.").font(.subheadline)
                primary("Prepare booking", "begin")
            } else if stage == .entry {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Verify your account").font(.headline)
                    Text("Use 4821 for this demo. The code stays on your phone.")
                        .font(.subheadline).foregroundStyle(theme.secondaryText)
                }
                if scene == .active {
                    TextField("Sample code", text: $code)
                        .keyboardType(.numberPad).autocorrectionDisabled().privacySensitive()
                        .padding(13).background(theme.raised, in: RoundedRectangle(cornerRadius: 13))
                        .onChange(of: code) { code = String(code.filter(\.isNumber).prefix(4)) }
                }
                if code.count == 4 && code != "4821" {
                    Text("That code doesn’t match. Try 4821.").font(.footnote)
                }
                controls("Verify", "verified", ready: code == "4821")
            } else if let fare, fare.valid, fare.isDuffel == duffel {
                Divider()
                if let flight = DuffelFlight(fare) {
                    DuffelItinerary(flight: flight)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        let itinerary = fare.itinerary.components(separatedBy: "\n")
                        Text(itinerary[0]).font(.headline)
                        ForEach(itinerary.dropFirst(), id: \.self) { Text($0).font(.subheadline.weight(.medium)) }
                        Text(fare.seat).font(.subheadline).foregroundStyle(theme.secondaryText)
                        Text("\(fare.traveler) · \(Text(fare.terms).fontWeight(.semibold))").font(.subheadline)
                    }
                }
                if stage == .review || stage == .booking {
                    VStack(spacing: 7) {
                        line("Fare", fare.price(fare.fare, itemized: duffel))
                        line("Taxes and fees", fare.price(fare.taxes + fare.fees, itemized: duffel))
                    }
                    .font(.subheadline).foregroundStyle(theme.secondaryText)
                    Divider()
                    line(fare.method, fare.price(fare.total) + " USD").font(.subheadline.weight(.semibold))
                    if stage == .review {
                        controls("Book for " + fare.price(fare.total), "approve")
                    } else {
                        HStack {
                            ProgressView()
                            Text(stage.title).font(.subheadline)
                        }.frame(maxWidth: .infinity, minHeight: 44)
                    }
                } else {
                    if duffel { Divider() }
                    line(fare.method, fare.price(fare.total) + " USD").font(.subheadline.weight(.semibold))
                    if let receipt {
                        HStack {
                            Text(duffel ? "Booking reference" : "Sample reference").foregroundStyle(theme.secondaryText)
                            if duffel { Spacer() }
                            Text(receipt).monospaced().fontWeight(.medium)
                        }.font(.footnote)
                    }
                }
            } else {
                Text("Couldn’t verify this fare.").font(.subheadline)
            }
        }
        .onChange(of: scene) { if scene != .active { code = "" } }
        .onChange(of: stage) { code = "" }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).background(theme.bubble, in: RoundedRectangle(cornerRadius: 22))
        .foregroundStyle(theme.text).disabled(busy)
    }

    private func line(_ label: String, _ value: String) -> some View {
        HStack { Text(label); Spacer(); Text(value).monospacedDigit() }
    }

    private func controls(_ title: String, _ action: String, ready: Bool = true) -> some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            Button("Cancel") { code = ""; act("stop") }
                .buttonStyle(.plain).font(.subheadline.weight(.medium)).frame(minHeight: 44)
            if ready {
                primary(title, action)
            } else {
                Text(title).font(.body.weight(.medium)).foregroundStyle(theme.text.opacity(0.70))
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(theme.text.opacity(0.09), in: Capsule())
                    .accessibilityAddTraits(.isButton).disabled(true)
            }
        }
    }

    private func primary(_ title: String, _ action: String) -> some View {
        Button { code = ""; act(action) } label: {
            Text(title).font(.body.weight(.semibold)).foregroundStyle(theme.canvas)
                .frame(maxWidth: .infinity, minHeight: 46).background(theme.text, in: Capsule())
        }.buttonStyle(.plain)
    }
}
#endif
