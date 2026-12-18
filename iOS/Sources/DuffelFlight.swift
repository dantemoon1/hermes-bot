#if DEBUG && targetEnvironment(simulator)
import Foundation
import HermesKit
import SwiftUI

/// Render only the single-passenger, nonstop sandbox contract the executor supports.
/// Keep local airline times in their original wall-clock zone on every phone.
struct DuffelFlight {
    let departure, arrival: Stop
    let flight, cabin, baggage, terms: String

    struct Stop {
        let date, time: String

        init?(_ raw: String) {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            guard let parsed = format.date(from: raw), format.string(from: parsed) == raw else { return nil }
            format.dateFormat = "MMM d, yyyy"
            date = format.string(from: parsed)
            format.dateFormat = "h:mm a"
            time = format.string(from: parsed)
        }
    }

    init?(_ fare: SampleFare) {
        let decoder = JSONDecoder()
        guard fare.merchant == "Duffel Airways", fare.method == "Duffel test balance",
              fare.offer.hasPrefix("off_"), fare.fees == 0,
              let passenger = try? decoder.decode([String: String].self, from: Data(fare.traveler.utf8)),
              passenger["given_name"] == "Alex", passenger["family_name"] == "Chen",
              passenger["id"]?.hasPrefix("pas_") == true,
              let route = try? decoder.decode([String].self, from: Data(fare.itinerary.utf8)),
              route.count == 8, route[0] == "SEA", route[1] == "ORD", route[4] == "ZZ", route[6] == "ZZ",
              route[5] == route[7], (1...5).contains(route[5].count), route[5].allSatisfy(\.isNumber),
              let depart = Stop(route[2]), let arrive = Stop(route[3]), route[2] < route[3],
              let seat = try? decoder.decode([JSONValue].self, from: Data(fare.seat.utf8)),
              seat.count == 4, let brand = seat[0].stringValue, !brand.isEmpty, seat[2] == .string("economy"),
              case .array(let bags) = seat[3],
              let rules = try? decoder.decode([JSONValue].self, from: Data(fare.terms.utf8)),
              rules.count == 3 else { return nil }
        var quantities: [String: Int] = [:]
        for bag in bags {
            guard let kind = bag["type"]?.stringValue, ["checked", "carry_on"].contains(kind),
                  quantities[kind] == nil, let count = bag["quantity"]?.numberValue,
                  (0...9).contains(count), count.rounded() == count else { return nil }
            quantities[kind] = Int(count)
        }
        guard let carry = quantities["carry_on"], let checked = quantities["checked"] else { return nil }
        func condition(_ key: String, label: String, disallowed: String) -> String? {
            guard let rule = rules[0][key], rules[1][key] == nil || rules[1][key] == .null || rules[1][key] == rule,
                  case .bool(let allowed) = rule["allowed"] else { return nil }
            if !allowed { return disallowed }
            guard rule["penalty_currency"] == .string("USD"), let raw = rule["penalty_amount"]?.stringValue,
                  raw.wholeMatch(of: /[0-9]{1,7}\.[0-9]{2}/) != nil,
                  let cents = Int(raw.replacingOccurrences(of: ".", with: "")) else { return nil }
            return cents == 0 ? "Free \(label)s" : "\(fare.price(cents)) \(label) fee"
        }
        guard let refund = condition("refund_before_departure", label: "refund", disallowed: "Nonrefundable"),
              let change = condition("change_before_departure", label: "change", disallowed: "No changes")
        else { return nil }
        departure = depart
        arrival = arrive
        flight = "ZZ \(route[5])"
        cabin = "\(brand) economy"
        baggage = "\(carry)\u{00a0}carry-on\(carry == 1 ? "" : "s") · \(checked)\u{00a0}checked bag\(checked == 1 ? "" : "s")"
        terms = "\(refund) · \(change)"
    }
}

struct DuffelItinerary: View {
    let flight: DuffelFlight

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    stop("Seattle", "SEA", flight.departure)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    stop("Chicago", "ORD", flight.arrival, trailing: true)
                }
                VStack(alignment: .leading, spacing: 10) {
                    stop("Seattle", "SEA", flight.departure)
                    stop("Chicago", "ORD", flight.arrival)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("\(flight.flight) · Nonstop · \(flight.cabin)").foregroundStyle(.secondary)
                Text("Alex Chen · \(flight.baggage)")
                Text(flight.terms).fontWeight(.medium)
            }
            .font(.subheadline)
        }
    }

    private func stop(_ city: String, _ airport: String, _ stop: DuffelFlight.Stop, trailing: Bool = false) -> some View {
        VStack(alignment: trailing ? .trailing : .leading, spacing: 3) {
            Text("\(city) (\(airport))").font(.subheadline.weight(.medium))
            Text(stop.time).font(.title2.weight(.semibold))
            Text(stop.date).font(.footnote).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }
}
#endif
