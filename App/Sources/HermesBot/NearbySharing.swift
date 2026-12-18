import dnssd
import HermesBotCore
import HermesBotUI
import HermesKit
import Network
import SwiftUI

/// The Mac only announces a service on its own interface. No listening socket,
/// gateway settings change, QR contents, credentials, or third-party host.
struct NearbySharing: View {
    let roster: RosterModel
    let address: String?
    @State private var sharing = false
    @State private var state = State.idle
    @Environment(\.colorScheme) private var scheme
    enum State: Equatable { case idle, checking, visible(String), setup, failed }

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 6) {
            Rectangle().fill(theme.hairline).frame(height: 1).padding(.bottom, 4)
            switch state {
            case .idle where address == nil:
                Text("While this is open, nearby devices can find this Mac and see if it still needs setup.")
            case .idle:
                Text("Let devices on this network find this Mac while this is open.")
            case .checking: Text("Checking this Mac…")
            case .visible(let host): Text("Visible nearby at \(host). Sign in on your phone.")
            case .setup: Text("Nearby devices can see this Mac needs setup. Follow the steps above.")
            case .failed: Text("Couldn’t show this Mac nearby. Check your network and local network access in System Settings.")
            }
            WhenHovered { hovered in
                Button {
                    state = .idle
                    sharing.toggle()
                } label: {
                    Text(state == .failed ? "Try again" : sharing ? "Stop showing" : "Show nearby")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(hovered ? theme.raisedHover : theme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                }
            }
            .buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .multilineTextAlignment(.center)
        .foregroundStyle(theme.secondaryText)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .onChange(of: roster.connectionID) { sharing = false; state = .idle }
        .onChange(of: address) { sharing = false; state = .idle }
        .task(id: sharing) {
            guard sharing else { return }
            await announce()
        }
    }

    static func ownAddress(_ address: String, networks: [NearbyServer.LAN] = NearbyServer.LAN.current) -> NearbyServer.LAN? {
        guard let url = GatewayEndpoint(address)?.baseURL, url.scheme == "http", url.path.isEmpty,
              UInt16(exactly: url.port ?? 80) != nil, url.port != 0 else { return nil }
        return networks.first { $0.address == url.host }
    }

    private func announce() async {
        state = .checking
        let network = address.flatMap { Self.ownAddress($0) } ?? (address == nil ? NearbyServer.LAN.current.first : nil)
        guard let network else { state = .failed; sharing = false; return }
        let port = address.flatMap { GatewayEndpoint($0)?.baseURL.port } ?? (address == nil ? GatewayProbe.webappPort : 80)
        let host = "\(network.address):\(port)"
        // A ticket-only Mac may also run the Webapp. Check its own Webapp port
        // and require the same installation before offering that route.
        var showAddress = address != nil
        if !showAddress, let endpoint = GatewayEndpoint(host) {
            showAddress = await roster.isLocalWebapp(endpoint)
        }
        guard !Task.isCancelled else { return }
        guard NearbyServer.LAN.current.contains(network) else { state = .idle; sharing = false; return }
        let announcement = NearbyAnnouncement()
        let result = announcement.register(network: network.index, ip: network.address,
                                           port: showAddress ? UInt16(port) : nil)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in
            guard !NearbyServer.LAN.current.contains(network) else { return }
            Task { @MainActor in announcement.stop() }
        }
        monitor.start(queue: .main)
        defer { monitor.cancel(); announcement.stop() }
        for await ok in result {
            guard !Task.isCancelled else { return }
            guard ok else { state = .failed; sharing = false; return }
            state = showAddress ? .visible(host) : .setup
        }
        if !Task.isCancelled { sharing = false; state = .idle }
    }
}

@MainActor
final class NearbyAnnouncement {
    private var service: DNSServiceRef?
    private let events = AsyncStream<Bool>.makeStream()

    static func record(ip: String, port: UInt16?) -> NWTXTRecord {
        guard let port else { return NWTXTRecord(["v":"1", "kind":"setup"]) }
        return NWTXTRecord(["v":"1", "kind":"server", "ip":ip, "port":String(port)])
    }

    func register(network: UInt32, ip: String, port: UInt16?) -> AsyncStream<Bool> {
        let data = Self.record(ip: ip, port: port).data
        // DNS-SD port zero hides a record. A setup hint uses the discard
        // service number and has no connectable endpoint in the record.
        let error = data.withUnsafeBytes { bytes in
            DNSServiceRegister(&service, 0, network, "Hermes on Mac", NearbyServer.service, "local.", nil,
                               (port ?? 9).bigEndian, UInt16(bytes.count), bytes.baseAddress, {
                _, _, error, _, _, _, context in
                guard let context else { return }
                MainActor.assumeIsolated {
                    let owner = Unmanaged<NearbyAnnouncement>.fromOpaque(context).takeUnretainedValue()
                    owner.events.continuation.yield(error == 0)
                }
            }, Unmanaged.passUnretained(self).toOpaque())
        }
        if error != 0 || DNSServiceSetDispatchQueue(service, .main) != 0 {
            events.continuation.yield(false)
            stop()
        }
        return events.stream
    }

    func stop() {
        if let service { DNSServiceRefDeallocate(service) }
        service = nil
        events.continuation.finish()
    }
}
