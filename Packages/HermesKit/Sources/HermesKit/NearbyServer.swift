import Darwin
import Foundation

/// Nearby is an untrusted suggestion. Only a numeric address on the announcing
/// LAN is eligible. No DNS lookup, sign-in, saved secret or HTTP request on browse.
public struct NearbyServer: Identifiable, Sendable, Equatable {
    public static let service = "_hermie._tcp"
    public let name: String
    public let endpoint: GatewayEndpoint?
    private let network: LAN?
    public var id: String { endpoint?.baseURL.absoluteString ?? "setup-" + name }

    /// A result can outlive its interface while the browser catches up.
    public func isCurrent(on networks: [LAN] = LAN.current) -> Bool {
        guard let network else {
            #if DEBUG && targetEnvironment(simulator)
            // Display-only fixture addresses must never contact real devices.
            return endpoint == GatewayEndpoint("127.0.0.1:9196")
            #else
            return false
            #endif
        }
        return networks.contains(network)
    }

    public struct LAN: Sendable, Equatable {
        public let index: UInt32
        public let address: String
        let mask: UInt32

        public static var current: [LAN] {
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0 else { return [] }
            defer { freeifaddrs(list) }
            var result: [LAN] = []
            while let pointer = list {
                let item = pointer.pointee
                list = item.ifa_next
                let flags = Int32(item.ifa_flags)
                guard flags & IFF_UP != 0, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                      let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET,
                      let mask = item.ifa_netmask, let device = item.ifa_name,
                      String(cString: device).hasPrefix("en") else { continue }
                let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let net = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let address = withUnsafeBytes(of: ip) { $0.map(String.init).joined(separator: ".") }
                guard Self.number(address) != nil else { continue }
                result.append(LAN(index: if_nametoindex(device), address: address, mask: net.bigEndian))
            }
            return result.sorted { $0.index < $1.index }
        }

        private static func number(_ address: String) -> UInt32? {
            var ip = in_addr()
            guard inet_pton(AF_INET, address, &ip) == 1,
                  withUnsafeBytes(of: ip, { $0.map(String.init).joined(separator: ".") }) == address else { return nil }
            let value = ip.s_addr.bigEndian
            guard value >> 24 == 10 || value >> 20 == 0xac1 || value >> 16 == 0xc0a8 else { return nil }
            return value
        }

        func contains(_ host: String) -> Bool {
            guard let local = Self.number(address), let peer = Self.number(host),
                  mask != 0, local & mask == peer & mask else { return false }
            return peer & ~mask != 0 && peer & ~mask != ~mask
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    public init(sampleName: String, address: String?) {
        name = sampleName
        network = nil
        endpoint = address.flatMap(GatewayEndpoint.init)
    }
    #endif

    public init?(name: String, record: [String: String], lan: LAN) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard record["v"] == "1", !clean.isEmpty, clean.utf8.count <= 63,
              clean.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        self.name = clean
        network = lan
        switch record["kind"] {
        case "setup" where record.count == 2:
            endpoint = nil
        case "server" where record.count == 4:
            guard let host = record["ip"], host != lan.address, lan.contains(host),
                  let raw = record["port"], let port = UInt16(raw), port > 0, String(port) == raw,
                  let url = GatewayEndpoint("http://\(host):\(port)") else { return nil }
            endpoint = url
        default: return nil
        }
    }

    /// Multiple service instances can describe the same server. Display names
    /// never determine which address receives a request.
    public static func choices(_ offers: [Self], excluding saved: Set<GatewayEndpoint>) -> [Self] {
        var seen = Set<String>()
        return offers.sorted { ($0.name, $0.id) < ($1.name, $1.id) }.filter {
            if let endpoint = $0.endpoint, saved.contains(endpoint) { return false }
            return seen.insert($0.id).inserted
        }
    }
}
