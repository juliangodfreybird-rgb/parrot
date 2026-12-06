#if !targetEnvironment(simulator)
import Darwin
import Foundation

enum LoopbackEndpoint {
    private static let address = "10.7.0.1"

    static func withAddress<Result>(
        port: UInt16,
        _ use: (UnsafePointer<sockaddr>, socklen_t) -> Result,
    ) -> Result {
        var ip = sockaddr_in()
        ip.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        ip.sin_family = sa_family_t(AF_INET)
        ip.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &ip.sin_addr)
        return withUnsafePointer(to: &ip) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                use($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    static func canConnect(port: UInt16) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { return false }
        defer { Darwin.close(socket) }
        guard fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let result = withAddress(port: port) { Darwin.connect(socket, $0, $1) }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var descriptor = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, 2_000) > 0 else { return false }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0
    }
}

/// Bonjour supplies the port. The connection itself always uses the VPN address.
final class RemotePairingDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let deviceID: String
    private var services: [NetService] = []
    private var matchingPort: UInt16?
    private var browseFailed = false
    private var ownAddresses: Set<String> = []

    init(deviceID: String) {
        self.deviceID = deviceID.lowercased()
    }

    func port() throws(DeviceLinkError) -> UInt16 {
        if let value = ProcessInfo.processInfo.environment["PARROT_REMOTE_PAIRING_PORT"],
           let port = UInt16(value), port > 0 { return port }

        ownAddresses = Self.localAddresses()
        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        defer {
            browser.stop()
            for service in services { service.stop() }
        }

        let deadline = Date(timeIntervalSinceNow: 6)
        while matchingPort == nil, !browseFailed, Date() < deadline {
            RunLoop.current.run(mode: .default, before: min(deadline, Date(timeIntervalSinceNow: 0.25)))
        }
        if let matchingPort { return matchingPort }
        let resolved = services.compactMap { UInt16(exactly: $0.port) }.filter { $0 > 0 }
        if !browseFailed, resolved.count == 1 { return resolved[0] }
        let detail = browseFailed
            ? "Local Network search was blocked"
            : "found \(services.count) pairing service\(services.count == 1 ? "" : "s"), none on this iPhone"
        throw .failure("Parrot couldn’t find this iPhone’s pairing service (\(detail)). Turn on LocalDevVPN, allow Local Network access for Parrot in Settings, and try again.")
    }

    /// The IP addresses of this iPhone's own network interfaces (scope suffix removed).
    private static func localAddresses() -> Set<String> {
        var result: Set<String> = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr else { continue }
            if let text = numericHost(address) { result.insert(text) }
        }
        return result
    }

    private static func numericHost(_ address: UnsafePointer<sockaddr>) -> String? {
        let family = Int32(address.pointee.sa_family)
        guard family == AF_INET || family == AF_INET6 else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        let text = String(cString: host)
        return text.split(separator: "%").first.map(String.init)?.lowercased()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        browseFailed = true
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        services.removeAll { $0 == service }
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard let port = UInt16(exactly: service.port), port > 0 else { return }
        // Best match: the service is hosted at one of this iPhone's own addresses.
        let hosts = (service.addresses ?? []).compactMap { data in
            data.withUnsafeBytes { raw in
                raw.baseAddress.flatMap { Self.numericHost($0.assumingMemoryBound(to: sockaddr.self)) }
            }
        }
        if hosts.contains(where: ownAddresses.contains) { matchingPort = port; return }
        // Also accept a service that names this device's ID.
        guard !deviceID.isEmpty else { return }
        let txt = service.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
        let fields = [service.name] + txt.values.compactMap { String(data: $0, encoding: .utf8) }
        if fields.contains(where: { $0.lowercased() == deviceID }) { matchingPort = port }
    }
}
#endif
