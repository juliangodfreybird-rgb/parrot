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
        func report(_ detail: String, reachable: Bool = false) -> Bool {
            ParrotLog.write(.connection, "VPN TCP \(address):\(port): \(detail)",
                            level: reachable ? .info : .error)
            return reachable
        }

        let socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { return report("socket failed, errno \(errno)") }
        defer { Darwin.close(socket) }
        guard fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else { return report("fcntl failed, errno \(errno)") }
        let result = withAddress(port: port) { Darwin.connect(socket, $0, $1) }
        if result == 0 { return report("reachable", reachable: true) }
        guard errno == EINPROGRESS else { return report("connect failed, errno \(errno)") }
        var descriptor = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
        let polled = poll(&descriptor, 1, 2_000)
        guard polled > 0 else {
            return report(polled == 0 ? "timed out after 2 seconds" : "poll failed, errno \(errno)")
        }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else {
            return report("getsockopt failed, errno \(errno)")
        }
        return error == 0 ? report("reachable", reachable: true) : report("connect failed, SO_ERROR \(error)")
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
           let port = UInt16(value), port > 0 {
            ParrotLog.write(.discovery, "Using configured remote pairing port \(port)")
            return port
        }

        ownAddresses = Self.localAddresses()
        ParrotLog.write(.discovery, "Browsing Bonjour; local addresses \(ownAddresses.sorted())")
        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        defer {
            ParrotLog.write(.discovery, "Bonjour browse ended with \(services.count) services")
            browser.stop()
            for service in services { service.stop() }
        }

        let deadline = Date(timeIntervalSinceNow: 6)
        while matchingPort == nil, !browseFailed, Date() < deadline {
            RunLoop.current.run(mode: .default, before: min(deadline, Date(timeIntervalSinceNow: 0.25)))
        }
        if let matchingPort { return matchingPort }
        let resolved = services.compactMap { UInt16(exactly: $0.port) }.filter { $0 > 0 }
        if !browseFailed {
            ParrotLog.write(.discovery, "Bonjour match timed out after 6 seconds; \(resolved.count) resolved services", level: .warning)
            if resolved.count == 1 {
                ParrotLog.write(.discovery, "Using port \(resolved[0]) from the sole resolved service")
                return resolved[0]
            }
        }
        let detail = browseFailed
            ? "Local Network search was blocked"
            : "found \(services.count) pairing service\(services.count == 1 ? "" : "s"), none on this iPhone"
        throw .failure("Parrot couldn’t find this iPhone’s pairing service (\(detail)). Turn on LocalDevVPN, allow Local Network access for Parrot in Settings, and try again.")
    }

    /// The IP addresses of this iPhone's own network interfaces (scope suffix removed).
    private static func localAddresses() -> Set<String> {
        var result: Set<String> = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else {
            ParrotLog.write(.discovery, "getifaddrs failed, errno \(errno)", level: .error)
            return result
        }
        guard let first = list else { return result }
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
        ParrotLog.write(.discovery, "Bonjour browse failed: \(errorDict)", level: .error)
        browseFailed = true
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        ParrotLog.write(.discovery, "Found Bonjour service \(service.name); \(services.count) currently found")
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        ParrotLog.write(.discovery, "Bonjour service removed: \(service.name)")
        services.removeAll { $0 == service }
    }

    func netService(_ service: NetService, didNotResolve errorDict: [String: NSNumber]) {
        ParrotLog.write(.discovery, "Bonjour service \(service.name) failed to resolve (3-second timeout): \(errorDict)", level: .error)
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        // Best match: the service is hosted at one of this iPhone's own addresses.
        let hosts = (service.addresses ?? []).compactMap { data in
            data.withUnsafeBytes { raw in
                raw.baseAddress.flatMap { Self.numericHost($0.assumingMemoryBound(to: sockaddr.self)) }
            }
        }
        ParrotLog.write(.discovery, "Resolved Bonjour service \(service.name): addresses \(hosts), port \(service.port)")
        guard let port = UInt16(exactly: service.port), port > 0 else {
            ParrotLog.write(.discovery, "Bonjour service \(service.name) returned an invalid port", level: .error)
            return
        }
        if let host = hosts.first(where: ownAddresses.contains) {
            ParrotLog.write(.discovery, "Matched Bonjour service \(service.name) on local address \(host)")
            matchingPort = port
            return
        }
        // Also accept a service that names this device's ID.
        guard !deviceID.isEmpty else {
            ParrotLog.write(.discovery, "Bonjour service \(service.name) had no local address match and no device ID was available")
            return
        }
        let txt = service.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
        let fields = [service.name] + txt.values.compactMap { String(data: $0, encoding: .utf8) }
        if fields.contains(where: { $0.lowercased() == deviceID }) {
            ParrotLog.write(.discovery, "Matched Bonjour service \(service.name) by device ID")
            matchingPort = port
        } else {
            ParrotLog.write(.discovery, "Bonjour service \(service.name) matched neither local addresses nor device ID")
        }
    }
}
#endif
