#if DEBUG && targetEnvironment(simulator)
import Foundation
import HermesKit

extension RosterModel {
    /// The disposable session authority checks this conversation on every call.
    /// Never forward a caller-supplied profile, session or browser target.
    public func browserExperiment(in target: ChatTarget, load: Int, fields: [String: JSONValue]) async throws -> JSONValue {
        guard let bot = target.bot, bot.name == "default", gatewayAddress?.hasPrefix("127.0.0.1:") == true,
              phase == .loaded, load == loadCount else { throw CancellationError() }
        let client = try await client(in: load)
        let live = try await chat(for: target).liveChat(of: bot, on: client, through: self)
        guard load == loadCount, await client.usesSessionAuthority else { throw CancellationError() }
        if fields["action"]?.stringValue == "approve" {
            guard fields["session_id"]?.stringValue == live.sessionID else { throw CancellationError() }
        }
        var params = fields
        params["profile"] = .string(bot.name)
        params["session_id"] = .string(live.sessionID)
        let result = try await client.request("plugin.hermie-device.journey", .object(params), timeout: .seconds(4))
        guard load == loadCount, !Task.isCancelled else { throw CancellationError() }
        if let quote = result["quote"] {
            guard quote["session"]?.stringValue == live.sessionID else { throw CancellationError() }
        }
        return result
    }
}
#endif
