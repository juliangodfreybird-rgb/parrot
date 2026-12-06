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

    init(deviceID: String) {
        self.deviceID = deviceID.lowercased()
    }

    func port() throws(DeviceLinkError) -> UInt16 {
        if let value = ProcessInfo.processInfo.environment["PARROT_REMOTE_PAIRING_PORT"],
           let port = UInt16(value), port > 0 { return port }

        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        defer {
            browser.stop()
            for service in services { service.stop() }
        }

        let deadline = Date(timeIntervalSinceNow: 4)
        while matchingPort == nil, !browseFailed, Date() < deadline {
            RunLoop.current.run(mode: .default, before: deadline)
        }
        if let matchingPort { return matchingPort }
        if !browseFailed, services.count == 1,
           let port = UInt16(exactly: services[0].port), port > 0 { return port }
        throw .failure("Parrot couldn’t find this iPhone’s pairing service. Turn on LocalDevVPN, allow Local Network access for Parrot in Settings, and try again.")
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
        guard !deviceID.isEmpty, let port = UInt16(exactly: service.port), port > 0 else { return }
        let txt = service.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
        let fields = [service.name] + txt.values.compactMap { String(data: $0, encoding: .utf8) }
        if fields.contains(where: { $0.lowercased() == deviceID }) { matchingPort = port }
    }
}
#endif
