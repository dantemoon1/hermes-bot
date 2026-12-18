import Foundation

/// What the host plugin says the watched browser is doing right now.
public enum BrowserWatchState: String, Codable, Sendable, Equatable {
    case watching, taking, `private`, idle, busy, unavailable
}

/// One observation of a watched browser task. Frames live only in memory as
/// decoded JPEG bytes; `Decodable`-only so raw frames are never accidentally re-encoded.
public struct BrowserWatchUpdate: Decodable, Sendable, Equatable {
    /// The largest JPEG frame Hermie keeps in memory.
    public static let maxJPEGBytes = 2_000_000

    public let state: BrowserWatchState
    public let origin: String
    public let title: String
    public let canTakeControl: Bool
    public let controlling: Bool
    public let epoch: Int
    public let frameID: String?
    public let jpegData: Data?
    public let width: Int
    public let height: Int
    public let capturedAt: Double?
    public let handedBackAt: Double?
    public let cardLive: Bool

    public init(state: BrowserWatchState, origin: String = "", title: String = "",
                canTakeControl: Bool = false, controlling: Bool = false, epoch: Int = 0,
                frameID: String? = nil, jpegData: Data? = nil, width: Int = 0, height: Int = 0,
                capturedAt: Double? = nil, handedBackAt: Double? = nil, cardLive: Bool = false) {
        self.state = state
        self.origin = origin
        self.title = title
        self.canTakeControl = canTakeControl
        self.controlling = controlling
        self.epoch = epoch
        self.frameID = frameID
        self.jpegData = jpegData
        self.width = width
        self.height = height
        self.capturedAt = capturedAt
        self.handedBackAt = handedBackAt
        self.cardLive = cardLive
    }

    private enum CodingKeys: String, CodingKey {
        case state, origin, title, controlling, epoch, width, height
        case canTakeControl = "can_take_control"
        case frameID = "frame_id"
        case jpegB64 = "jpeg_b64"
        case capturedAt = "captured_at"
        case handedBackAt = "handed_back_at"
        case cardLive = "card_live"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decode(BrowserWatchState.self, forKey: .state)
        origin = (try? container.decode(String.self, forKey: .origin)) ?? ""
        title = (try? container.decode(String.self, forKey: .title)) ?? ""
        canTakeControl = (try? container.decode(Bool.self, forKey: .canTakeControl)) ?? false
        controlling = (try? container.decode(Bool.self, forKey: .controlling)) ?? false
        epoch = (try? container.decode(Int.self, forKey: .epoch)) ?? 0
        frameID = try? container.decode(String.self, forKey: .frameID)
        jpegData = Self.jpeg(fromBase64: try? container.decode(String.self, forKey: .jpegB64))
        width = (try? container.decode(Int.self, forKey: .width)) ?? 0
        height = (try? container.decode(Int.self, forKey: .height)) ?? 0
        capturedAt = try? container.decode(Double.self, forKey: .capturedAt)
        handedBackAt = try? container.decode(Double.self, forKey: .handedBackAt)
        cardLive = (try? container.decode(Bool.self, forKey: .cardLive)) ?? false
    }

    /// Decode a JPEG frame from base64, refusing empty, malformed, non-JPEG and
    /// oversized payloads. A refused payload becomes no frame rather than an error.
    static func jpeg(fromBase64 encoded: String?) -> Data? {
        guard let encoded, !encoded.isEmpty,
              encoded.utf8.count <= ((maxJPEGBytes + 2) / 3) * 4,
              let data = Data(base64Encoded: encoded),
              data.count >= 3, data.count <= maxJPEGBytes,
              data.starts(with: [0xFF, 0xD8, 0xFF]) else { return nil }
        return data
    }
}

/// Keys takeover can press in the watched page.
public enum BrowserWatchKey: String, Sendable, Equatable, CaseIterable {
    case enter = "Enter"
    case backspace = "Backspace"
    case tab = "Tab"
    case escape = "Escape"
    case arrowUp = "ArrowUp"
    case arrowDown = "ArrowDown"
    case arrowLeft = "ArrowLeft"
    case arrowRight = "ArrowRight"
}

/// One bounded input while the owner controls the watched page. Coordinates are
/// normalized to the viewport. Text is capped at 1024 UTF-8 bytes.
public enum BrowserWatchInput: Sendable, Equatable {
    case tap(x: Double, y: Double)
    case scroll(x: Double, y: Double, dx: Double, dy: Double)
    case text(String)
    case key(BrowserWatchKey)
}

/// A refusal from the host browser watch route.
public enum BrowserWatchError: Error, Sendable, Equatable {
    case unavailable, busy, `private`, notControlling, staleEpoch, invalid
}

extension GatewayClient {
    /// Read the current watch state. Does not wait for a frame.
    public func browserStatus(sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        try await browser(.object([
            "profile": .string(profile), "action": .string("status"),
            "session_id": .string(sessionID), "viewer": .string(viewer)
        ]), profile: profile)
    }

    /// Long-poll for the next eligible frame. `last` is the frame already held.
    public func browserFrame(sessionID: String, profile: String, viewer: String, last: String?,
                             waitMs: Int = 10_000) async throws -> BrowserWatchUpdate {
        guard (0...15_000).contains(waitMs), last.map({ $0.utf8.count <= 128 }) ?? true else {
            throw BrowserWatchError.invalid
        }
        var payload: [String: JSONValue] = [
            "profile": .string(profile), "action": .string("frame"),
            "session_id": .string(sessionID), "viewer": .string(viewer),
            "wait_ms": .number(Double(waitMs)),
        ]
        if let last { payload["last"] = .string(last) }
        return try await browser(.object(payload), profile: profile, timeout: .seconds(20))
    }

    /// Request exclusive input for this viewer. `force` replaces a stale holder.
    public func browserTakeControl(sessionID: String, profile: String, viewer: String,
                                   force: Bool = false) async throws -> BrowserWatchUpdate {
        try await browser(.object([
            "profile": .string(profile), "action": .string("take"),
            "session_id": .string(sessionID), "viewer": .string(viewer), "force": .bool(force)
        ]), profile: profile)
    }

    /// Send one input to the controlled page. Never logged.
    public func browserSendInput(_ input: BrowserWatchInput, epoch: Int, sessionID: String,
                                 profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        guard epoch >= 0 else { throw BrowserWatchError.invalid }
        var payload: [String: JSONValue] = [
            "profile": .string(profile), "action": .string("input"),
            "session_id": .string(sessionID), "viewer": .string(viewer),
            "epoch": .number(Double(epoch)),
        ]
        for (key, value) in try Self.browserInput(input) {
            payload[key] = value
        }
        return try await browser(.object(payload), profile: profile)
    }

    /// Go back in the controlled tab.
    public func browserBack(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        guard epoch >= 0 else { throw BrowserWatchError.invalid }
        return try await browser(.object([
            "profile": .string(profile), "action": .string("back"),
            "session_id": .string(sessionID), "viewer": .string(viewer), "epoch": .number(Double(epoch))
        ]), profile: profile)
    }

    /// Reload the controlled tab.
    public func browserReload(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        guard epoch >= 0 else { throw BrowserWatchError.invalid }
        return try await browser(.object([
            "profile": .string(profile), "action": .string("reload"),
            "session_id": .string(sessionID), "viewer": .string(viewer), "epoch": .number(Double(epoch))
        ]), profile: profile)
    }

    /// Hand input control back to the agent.
    public func browserHandBack(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        guard epoch >= 0 else { throw BrowserWatchError.invalid }
        return try await browser(.object([
            "profile": .string(profile), "action": .string("hand_back"),
            "session_id": .string(sessionID), "viewer": .string(viewer), "epoch": .number(Double(epoch))
        ]), profile: profile)
    }

    /// One request on the sealed route the device plugin uses. The plugin checks
    /// the profile and session itself; this side refuses an unsafe transport, a
    /// socket that is not the gateway's session authority, or malformed inputs.
    private func browser(_ params: JSONValue, profile: String, timeout: Duration = .seconds(30)) async throws -> BrowserWatchUpdate {
        guard profile.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) != nil else { throw BrowserWatchError.invalid }
        guard let sessionID = params["session_id"]?.stringValue, Self.browserID(sessionID),
              let viewer = params["viewer"]?.stringValue, Self.viewerID(viewer) else {
            throw BrowserWatchError.invalid
        }
        let route = privateRoute
        guard await connectionIsTrusted(), await sessionAuthorityOnceGreeted(),
              await permitsPrivateRequest(route) else { throw BrowserWatchError.unavailable }
        let response: JSONValue
        do {
            response = try await request("plugin.hermie-device.browser", params, timeout: timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BrowserWatchError.unavailable
        }
        guard await permitsPrivateRequest(route), let reply = try? response.decode(BrowserReply.self) else {
            throw BrowserWatchError.unavailable
        }
        if reply.ok == false || (reply.ok == nil && reply.error != nil) {
            throw Self.browserFailure(reply.error)
        }
        if let update = reply.update { return update }
        guard let update = try? response.decode(BrowserWatchUpdate.self) else { throw BrowserWatchError.unavailable }
        return update
    }

    private static func browserID(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 512 }
    private static func viewerID(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 64 }

    private static func browserFailure(_ reason: String?) -> BrowserWatchError {
        switch reason {
        case "busy": return .busy
        case "private": return .private
        case "not_controlling": return .notControlling
        case "stale_epoch": return .staleEpoch
        case "invalid": return .invalid
        default: return .unavailable
        }
    }

    /// Encode one input from its typed case as flat top-level RPC fields matching `browser_view.py`.
    private static func browserInput(_ input: BrowserWatchInput) throws -> [String: JSONValue] {
        switch input {
        case .tap(let x, let y):
            guard unit(x), unit(y) else { throw BrowserWatchError.invalid }
            return ["kind": .string("tap"), "x": .number(x), "y": .number(y)]
        case .scroll(let x, let y, let dx, let dy):
            guard unit(x), unit(y), dx.isFinite, dy.isFinite else { throw BrowserWatchError.invalid }
            return [
                "kind": .string("scroll"), "x": .number(x), "y": .number(y),
                "dx": .number(dx), "dy": .number(dy)
            ]
        case .text(let text):
            guard !text.isEmpty, !text.contains("\0"), text.utf8.count <= 1024 else { throw BrowserWatchError.invalid }
            return ["kind": .string("text"), "text": .string(text)]
        case .key(let key):
            return ["kind": .string("key"), "key": .string(key.rawValue)]
        }
    }

    private static func unit(_ value: Double) -> Bool { value.isFinite && (0...1).contains(value) }

    private struct BrowserReply: Decodable {
        let ok: Bool?
        let error: String?
        let update: BrowserWatchUpdate?
    }
}
