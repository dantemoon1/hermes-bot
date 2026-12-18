import Foundation
import HermesKit

/// A display hint for a normal Markdown table. These are never gateway requests.
/// In particular email content alone cannot request a send or report delivery.
public enum ReplyPresentation: String, CaseIterable, Sendable {
    case compare, trend, metrics, timeline, places, products, email, schedule, reservation, purchase

    public var telemetryKind: TelemetryEvent.ReplyCardKind {
        switch self {
        case .compare: .compare
        case .trend: .trend
        case .metrics: .metrics
        case .timeline: .timeline
        case .places: .places
        case .products: .products
        case .email: .email
        case .schedule: .schedule
        case .reservation: .reservation
        case .purchase: .purchase
        }
    }

    public var isAction: Bool { self == .email || self == .schedule || self == .reservation || self == .purchase }

    public var actionSymbol: String {
        switch self {
        case .schedule: "calendar"
        case .reservation: "fork.knife"
        case .purchase: "bag"
        default: "envelope"
        }
    }

    public var preview: String {
        switch self {
        case .compare: "Comparison"
        case .metrics: "Key figures"
        case .timeline: "Timeline"
        case .trend: "Trend"
        case .places: "Places"
        case .products: "Products"
        case .email: "Email"
        case .schedule: "Calendar event"
        case .reservation: "Reservation"
        case .purchase: "Order"
        }
    }

    var allowsDetail: Bool {
        switch self {
        case .metrics, .timeline, .places, .products: true
        case .compare, .trend, .email, .schedule, .reservation, .purchase: false
        }
    }

    func accepts(_ rows: [[String]]) -> Bool {
        guard let heading = rows.first, rows.count >= 2, rows.count <= 32,
              heading.enumerated().allSatisfy({ column, cell in
                  cell.utf8.count <= 512 && (!cell.isEmpty || (self == .compare && column == 0))
              }),
              rows.dropFirst().allSatisfy({ row in
                  row.count == heading.count && row.enumerated().allSatisfy { column, cell in
                      cell.utf8.count <= 512 && (!cell.isEmpty || (column == 2 && allowsDetail))
                  }
              }) else { return false }
        switch self {
        case .compare: return (3...5).contains(heading.count)
        case .trend:
            return heading.count == 2 && rows.count >= 3 &&
                Set(rows.dropFirst().map { $0[0] }).count == rows.count - 1 &&
                rows.dropFirst().allSatisfy { Self.number($0[1]) != nil }
        case .purchase:
            // One final, one-time retail checkout. No links, raw payment credentials
            // or open-ended amounts. The rendered summary uses every field.
            guard rows.count == 2, heading.map({ $0.lowercased() }) ==
                    ["merchant", "items", "delivery", "payment", "terms", "total"] else { return false }
            let row = rows[1]
            guard row.allSatisfy({ cell in
                !cell.unicodeScalars.contains(where: {
                    $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0)
                })
            }) else { return false }
            return Self.merchant(row[0]) && Self.paymentMethod(row[3]) && Self.amount(row[5])
        case .schedule, .reservation:
            let columns = self == .schedule ? ["event", "start", "minutes"] : ["place", "start", "guests"]
            guard rows.count == 2, heading.map({ $0.lowercased() }) == columns,
                  Self.start(rows[1][1]) != nil,
                  let count = Int(rows[1][2]), String(count) == rows[1][2],
                  (1...(self == .schedule ? 1440 : 99)).contains(count) else { return false }
            return true
        case .email:
            return rows.count == 2 && heading.map { $0.lowercased() } == ["to", "subject", "message"]
        case .metrics, .timeline, .places, .products: return (2...3).contains(heading.count)
        }
    }

    // Foundation normalizes impossible dates and times. Only offer a button
    // for an exact, minute-precision match to the wall time the user sees.
    // Accepts explicit-offset ISO-8601 (with optional `:00` seconds) as well as
    // bare local ISO timestamps (interpreted in `localTimeZone` and returned with
    // an explicit offset in `canonical` so a UTC gateway books the approved time).
    public static func start(
        _ raw: String,
        localTimeZone: TimeZone = .current
    ) -> (instant: Date, offset: TimeZone, canonical: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if let match = trimmed.wholeMatch(of: /([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2})(?::00)?(Z|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00))/) {
            let normalized = "\(match.output.1):00\(match.output.2)"
            let suffix = String(match.output.2)
            guard let instant = try? Date(normalized, strategy: .iso8601),
                  let offset = TimeZone(identifier: suffix == "Z" ? "GMT" : "GMT" + suffix),
                  instant.formatted(Date.ISO8601FormatStyle(timeZone: offset)).prefix(19) == normalized.prefix(19)
            else { return nil }
            return (instant, offset, normalized)
        }
        if let match = trimmed.wholeMatch(of: /([0-9]{4}-[0-9]{2}-[0-9]{2})[T ]([0-9]{2}:[0-9]{2})(?::00)?/) {
            let wall = "\(match.output.1)T\(match.output.2):00"
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = localTimeZone
            formatter.isLenient = false
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            guard let instant = formatter.date(from: wall) else { return nil }
            let style = Date.ISO8601FormatStyle(timeZone: localTimeZone)
                .year().month().day()
                .dateTimeSeparator(.standard)
                .time(includingFractionalSeconds: false)
                .timeZone(separator: .colon)
            let canonical = instant.formatted(style)
            guard canonical.prefix(19) == wall else { return nil }
            return (instant, localTimeZone, canonical)
        }
        return nil
    }

    public static func draftMessage(_ value: String) -> String {
        value.replacingOccurrences(of: "<br>", with: "\n", options: .caseInsensitive)
    }

    /// Show a saved payment method without assuming it ends in four digits.
    /// `Visa 4242` gains a mask, an already masked value is left alone, and a
    /// named method such as Apple Pay passes through unchanged.
    static func maskedPayment(_ value: String) -> String {
        guard !value.contains("•"), value.utf8.count <= 64 else { return value }
        let suffix = String(value.suffix(4))
        guard suffix.count == 4, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) else { return value }
        let head = String(value.dropLast(4)).trimmingCharacters(in: .whitespaces)
        return (head.isEmpty ? "" : head + " ") + "•••• " + suffix
    }

    /// A bare domain or `Brand Name (field.example)`. A URL, path or link is not a merchant.
    static func merchant(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 512,
              !text.contains("://"), !text.contains("/"), !text.contains("\\"), !text.contains("@"),
              !text.contains("["), !text.contains("]"), !text.contains("<"), !text.contains(">"),
              !text.contains("{"), !text.contains("}"),
              text.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
              }) else { return false }
        if domain(text) { return true }
        guard text.hasSuffix(")"), let open = text.lastIndex(of: "(") else { return false }
        let brand = String(text[text.startIndex..<open]).trimmingCharacters(in: .whitespaces)
        let host = String(text[text.index(after: open)..<text.index(before: text.endIndex)])
        return !brand.isEmpty && brand.utf8.count <= 120 && !brand.contains("(") && !brand.contains(")")
            && domain(host)
    }

    /// ASCII host labels with a real top-level domain and optional valid TCP port. Paths and schemes never match.
    static func domain(_ text: String) -> Bool {
        let parts = text.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        let host = String(parts[0])
        guard host.wholeMatch(of: /(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}/) != nil else {
            return false
        }
        if parts.count == 2 {
            let portText = String(parts[1])
            guard portText.wholeMatch(of: /[1-9][0-9]{0,4}/) != nil,
                  let port = Int(portText), (1...65535).contains(port) else { return false }
        }
        return true
    }

    /// A saved method's display name or mask. Never a 12+ digit run that could be a PAN.
    static func paymentMethod(_ text: String) -> Bool {
        guard (1...64).contains(text.count),
              text.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
              }) else { return false }
        return text.filter(\.isNumber).count < 12
    }

    private static let zeroDecimalCurrencies: Set<String> = [
        "BIF", "CLP", "DJF", "GNF", "ISK", "JPY", "KMF", "KRW", "PYG",
        "RWF", "UGX", "VND", "VUV", "XAF", "XOF", "XPF"
    ]

    /// An exact, non-zero amount in a currency. No negative, open-ended or vague totals.
    static func amount(_ text: String) -> Bool {
        guard text.utf8.count <= 32 else { return false }
        let code: String?
        let rest: String
        if text.hasPrefix("$") {
            code = nil
            rest = String(text.dropFirst())
        } else {
            guard let space = text.firstIndex(of: " ") else { return false }
            let prefix = String(text[..<space])
            guard prefix.count == 3,
                  prefix.unicodeScalars.allSatisfy({ ("A"..."Z").contains(Character($0)) })
            else { return false }
            code = prefix
            rest = String(text[text.index(after: space)...])
        }
        guard let match = rest.wholeMatch(of: /([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.([0-9]{2}))?/) else {
            return false
        }
        let digits = String(match.1).replacingOccurrences(of: ",", with: "")
        guard digits.count <= 7, let whole = Int(digits) else { return false }
        if let fraction = match.2 { return whole > 0 || (Int(fraction) ?? 0) > 0 }
        guard let code, zeroDecimalCurrencies.contains(code) else { return false }
        return whole > 0
    }

    static func number(_ text: String) -> Double? {
        guard text.utf8.count <= 22, text.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil,
              let value = Double(text), abs(value) <= 1e14 else { return nil }
        return value
    }
}
