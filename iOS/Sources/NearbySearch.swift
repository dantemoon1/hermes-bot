import HermesKit
import Network
import SwiftUI
import dnssd

/// A local choice to browse again, never a claim about current OS permission.
@MainActor @Observable
final class NearbySearch {
    enum State { case idle, searching, listening, denied, failed }
    private(set) var state = State.idle
    private(set) var offers: [NearbyServer] = []
    private(set) var requested = UserDefaults.standard.bool(forKey: "findNearbyHermes")
    private var generation = UUID()

    func start() {
        requested = true
        #if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "HermieSetupFixture") { return }
        #endif
        UserDefaults.standard.set(true, forKey: "findNearbyHermes")
    }

    func browse(while active: Bool) async {
        let id = UUID()
        generation = id
        offers = []
        state = .idle
        guard active else { return }
        state = .searching
        #if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "HermieSetupFixture"),
           let mode = UserDefaults.standard.string(forKey: "NearbyFixture") {
            switch mode {
            case "denied": state = .denied
            case "empty": state = .listening
            case "setup": offers = [.init(sampleName: "Studio Mac", address: nil)]
            case "signin": offers = [.init(sampleName: "Test Mac", address: "127.0.0.1:9196")]
            default:
                offers = [.init(sampleName: "Home NAS", address: "192.168.1.20:9120"),
                          .init(sampleName: "Studio Mac", address: "192.168.1.32:9120")]
            }
            return
        }
        #endif
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NearbyServer.service, domain: "local."), using: .tcp)
        let (stream, updates) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(8))
        browser.stateUpdateHandler = { status in
            switch status {
            case .waiting(let error), .failed(let error):
                updates.yield(.problem(error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) ? .denied : .failed))
            case .ready: updates.yield(.ready)
            default: break
            }
        }
        browser.browseResultsChangedHandler = { results, _ in updates.yield(.found(results)) }
        browser.start(queue: .main)
        let timer = Task {
            try await Task.sleep(for: .seconds(4))
            updates.yield(.settle)
        }
        defer {
            updates.finish()
            timer.cancel()
            browser.cancel()
        }
        for await event in stream {
            guard generation == id, !Task.isCancelled else { return }
            switch event {
            case .problem(let issue): offers = []; state = issue
            case .ready: if state != .searching { state = .listening }
            case .settle: if state == .searching { state = .listening }
            case .found(let results):
                let networks = NearbyServer.LAN.current
                offers = results.compactMap { result in
                    guard case .service(let name, _, _, let interface) = result.endpoint,
                          case .bonjour(let txt) = result.metadata else { return nil }
                    let links = result.interfaces.isEmpty ? [interface].compactMap { $0 } : Array(result.interfaces)
                    for network in networks where links.contains(where: { $0.index == Int(network.index) }) {
                        if let server = NearbyServer(name: name, record: txt.dictionary, lan: network) { return server }
                    }
                    return nil
                }
            }
        }
    }

    private enum Event: Sendable {
        case ready, settle, found(Set<NWBrowser.Result>), problem(State)
    }
}
