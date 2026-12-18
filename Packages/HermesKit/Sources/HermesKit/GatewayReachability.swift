import Foundation
import os

/// Reachability of the Webapp at this instant. No login attempt, agent or saved state.
public enum GatewayReachability: Equatable, Sendable {
    case answered(cellular: Bool)
    case differentServer
    case unavailable
    case unreachable

    static func check(_ endpoint: GatewayEndpoint, expectedID: String?) async -> Self {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 7
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let metrics = Transfer()
        let session = URLSession(configuration: config, delegate: metrics, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: endpoint.url(path: "/api/status"))
        guard let (data, response) = try? await session.data(for: request) else { return .unreachable }
        return interpret(data, response: response, expectedID: expectedID, cellular: metrics.cellular.withLock { $0 })
    }

    static func interpret(_ data: Data, response: URLResponse, expectedID: String?, cellular: Bool) -> Self {
        guard let status = GatewayProbe.hermesStatus(data, response: response) else { return .unavailable }
        if let expectedID, let reported = status["install_id"]?.stringValue, reported != expectedID {
            return .differentServer
        }
        return .answered(cellular: cellular)
    }

    // Only call it cellular when the actual request used cellular. VPNs can
    // obscure the underlying interface, so a negative value never proves Wi-Fi.
    private final class Transfer: NSObject, URLSessionTaskDelegate {
        let cellular = OSAllocatedUnfairLock(initialState: false)

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            nil
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            cellular.withLock { $0 = metrics.transactionMetrics.last?.isCellular == true }
        }
    }
}
