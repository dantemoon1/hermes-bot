import Foundation

/// On-demand, strictly local diagnostics ring buffer (Layer 2).
///
/// - Stores only the last `capacity` (200) sanitized app/gateway state transitions in memory.
/// - Never written to disk and never uploaded automatically.
/// - Automatically scrubs URLs, hostnames/ports, IP addresses, credentials/tokens, emails,
///   and local file paths on both `record` and `export`.
/// - Callers must never pass chat messages, prompts, bot names, or Apple Health data.
public final class DiagnosticLog: @unchecked Sendable {
    public enum Category: String, Sendable, CaseIterable {
        case app, setup, gateway, chat, push, device, browser, plugins
    }

    public struct Entry: Sendable, Equatable {
        public let timestamp: Date
        public let category: Category
        public let message: String
    }

    public static let defaultCapacity = 200
    public static let shared = DiagnosticLog()

    private let lock = NSLock()
    private let capacity: Int
    private let now: @Sendable () -> Date
    private var entries: [Entry] = []

    public init(capacity: Int = defaultCapacity, now: @escaping @Sendable () -> Date = { Date() }) {
        self.capacity = max(1, capacity)
        self.now = now
    }

    /// Appends a scrubbed state transition to the in-memory ring buffer.
    public func record(_ category: Category, _ message: String) {
        let scrubbed = Self.scrub(message)
        guard !scrubbed.isEmpty else { return }
        let entry = Entry(timestamp: now(), category: category, message: scrubbed)
        lock.withLock {
            entries.append(entry)
            if entries.count > capacity {
                entries.removeFirst(entries.count - capacity)
            }
        }
    }

    /// Snapshot of currently buffered entries, oldest first.
    public var snapshot: [Entry] {
        lock.withLock { entries }
    }

    /// Clears all buffered entries.
    public func clear() {
        lock.withLock { entries.removeAll() }
    }

    /// Renders a scrubbed plain-text diagnostics report for user review before copying or sharing.
    public func exportReport(
        appVersion: String? = nil,
        platform: TelemetryPlatform? = nil,
        osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        gatewayVersion: TelemetryEvent.GatewayVersionBucket = .unknown
    ) -> String {
        let items = snapshot
        let version = Telemetry.sanitizeAppVersion(
            appVersion ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        )
        let platformName: String = {
            if let platform { return platform.rawValue }
            #if os(macOS)
            return TelemetryPlatform.macos.rawValue
            #else
            return TelemetryPlatform.ios.rawValue
            #endif
        }()
        let generatedAt = Self.formatTimestamp(now())

        var lines: [String] = [
            "Hermie Diagnostics (scrubbed — review before sharing)",
            "App: \(version) · Platform: \(platformName) · OS: \(osMajor) · Gateway: \(gatewayVersion.rawValue)",
            "Generated: \(generatedAt) · Lines: \(items.count)",
            "---",
        ]
        if items.isEmpty {
            lines.append("(no recent state transitions recorded in this session)")
        } else {
            for item in items {
                let ts = Self.formatTimestamp(item.timestamp)
                lines.append("[\(ts)] [\(item.category.rawValue)] \(Self.scrub(item.message))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Defense-in-depth redaction for URLs, IPs, hostnames/ports, tokens/secrets, emails, and paths.
    public static func scrub(_ input: String) -> String {
        var text = input
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // 1. Full URLs first (including all query params / credentials) so secretKV doesn't split them.
        text = replace(Self.urlRegex, in: text, with: "<url>")

        // 2. Authorization headers (Bearer / Basic) and key=value secrets (including quoted values).
        text = replace(Self.authHeaderRegex, in: text, with: "$1 <redacted>")
        text = replace(Self.quotedSecretKVRegex, in: text, with: "$1=<redacted>")
        text = replace(Self.secretKVRegex, in: text, with: "$1=<redacted>")

        // 3. Emails
        text = replace(Self.emailRegex, in: text, with: "<email>")

        // 4. IPv6 (bracketed, :: compressed, or >= 3 colons — never plain HH:MM:SS times) and IPv4
        text = replace(Self.ipv6Regex, in: text, with: "<ip>")
        text = replace(Self.ipv4Regex, in: text, with: "<ip>")

        // 5. Local paths (POSIX and Windows)
        text = replace(Self.pathRegex, in: text, with: "<path>")
        text = replace(Self.windowsPathRegex, in: text, with: "<path>")

        // 6. Bare local/Tailscale hostnames and host:port pairs (including single-label localhost:8642)
        text = replace(Self.hostPortRegex, in: text, with: "<host>")
        text = replace(Self.localHostnameRegex, in: text, with: "<host>")

        // 7. Known API key prefixes and long opaque tokens (JWTs, hex/base64 secrets >= 24 chars)
        text = replace(Self.prefixedSecretRegex, in: text, with: "<redacted>")
        text = replace(Self.opaqueTokenRegex, in: text, with: "<redacted>")

        // Bound individual line length to keep exports compact and prevent accidental blob dumps.
        if text.count > 240 {
            text = String(text.prefix(237)) + "..."
        }
        return text
    }

    // MARK: - Compiled Regexes

    private static let urlRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:https?|wss?|file)://[^\s<>'")\]]+"#
    )
    private static let authHeaderRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{6,}"#
    )
    private static let quotedSecretKVRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:["']|\b)(token|access[_-]?token|refresh[_-]?token|password|passwd|secret|client[_-]?secret|api[_-]?key|session[_-]?token|authorization|cookie|install[_-]?id)["']?\s*[:=]\s*(?:"[^"]*"|'[^']*')"#
    )
    private static let secretKVRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:["']|\b)(token|access[_-]?token|refresh[_-]?token|password|passwd|secret|client[_-]?secret|api[_-]?key|session[_-]?token|authorization|cookie|install[_-]?id)["']?\s*[:=]\s*[^\s,;'"&}]{1,}"#
    )
    private static let emailRegex = try! NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#
    )
    // Matches bracketed IPv6, :: shorthand (e.g. ::1, fe80::1), or 4+ colon-separated hex groups.
    // Deliberately excludes plain wall-clock timestamps like 12:30:45.
    private static let ipv6Regex = try! NSRegularExpression(
        pattern: #"(?:\[[0-9a-fA-F:]{2,39}\](?::\d{1,5})?|\b(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}\b|(?<![A-Za-z0-9:])(?:[0-9a-fA-F]{1,4})?::(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4})*)?(?![A-Za-z0-9:]))"#
    )
    private static let ipv4Regex = try! NSRegularExpression(
        pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?\b"#
    )
    private static let pathRegex = try! NSRegularExpression(
        pattern: #"(?:(?:/Users|/home|/var|/private/var|/private/tmp|/tmp|/Library|/opt|/usr|/etc|/root|/Volumes|/Applications)/[^\s,;'"\)\]]+|~/[^\s,;'"\)\]]+)"#
    )
    private static let windowsPathRegex = try! NSRegularExpression(
        pattern: #"\b[A-Za-z]:\\[^\s,;'"\)\]]+"#
    )
    private static let hostPortRegex = try! NSRegularExpression(
        pattern: #"\b[A-Za-z][A-Za-z0-9-]*(?:\.[A-Za-z0-9-]+)*:\d{2,5}\b"#
    )
    private static let localHostnameRegex = try! NSRegularExpression(
        pattern: #"(?i)\b[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9-]+)*\.(?:local|lan|home\.arpa|ts\.net)\b"#
    )
    private static let prefixedSecretRegex = try! NSRegularExpression(
        pattern: #"\b(?:sk-[A-Za-z0-9_-]{12,}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{6,}|gh[pousr]_[A-Za-z0-9]{16,})\b"#
    )
    private static let opaqueTokenRegex = try! NSRegularExpression(
        pattern: #"\b(?=[A-Za-z0-9+/_-]{24,}\b)(?=[A-Za-z0-9+/_-]*[0-9])(?=[A-Za-z0-9+/_-]*[A-Za-z])[A-Za-z0-9+/_-]{24,}={0,2}\b"#
    )

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func formatTimestamp(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }
}
