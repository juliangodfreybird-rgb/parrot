#if os(macOS)
import CryptoKit
import Darwin
import Foundation

enum TunnelInstallation {
    static let support = URL(fileURLWithPath: "/Library/Application Support/Parrot", isDirectory: true)
    static let plist = "/Library/LaunchDaemons/app.parrot.tunneld.plist"
    static let socket = support.appendingPathComponent("run/\(getuid())/tunnels.sock").path
    static let runtime = support.appendingPathComponent("runtime", isDirectory: true)
    static let python = runtime.appendingPathComponent("venv/bin/python3.14")

    static func updateAvailable(at directory: URL = runtime) -> Bool {
        TunnelPayloadHashes.files.contains { name, embeddedHash in
            guard name != "install-connection.sh",
                  let contents = ParrotLog.optional(.tunnel, "TunnelHealth.updateAvailable", operation: { try Data(contentsOf: directory.appendingPathComponent(name)) }) else {
                return false
            }
            let installedHash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
            return installedHash != embeddedHash
        }
    }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: plist)
            || FileManager.default.fileExists(atPath: runtime.path)
    }
}

enum TunnelHealth {
    private struct Entry: Decodable {
        let address: String
        let port: Int

        enum CodingKeys: String, CodingKey {
            case address = "tunnel-address"
            case port = "tunnel-port"
        }
    }

    private final class LoopbackOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 0.75
        configuration.timeoutIntervalForResource = 1
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: LoopbackOnly(), delegateQueue: nil)
    }()

    static func accepts(statusCode: Int, body: Data) -> Bool {
        guard statusCode == 200,
              let devices = ParrotLog.optional(.tunnel, "TunnelHealth.accepts", operation: { try JSONDecoder().decode([String: [Entry]].self, from: body) }) else {
            return false
        }
        return devices.values.flatMap { $0 }.allSatisfy {
            !$0.address.isEmpty && (1...65_535).contains($0.port)
        }
    }

    static func managedListingIsValid(_ body: Data) -> Bool {
        guard let devices = ParrotLog.optional(.tunnel, "TunnelHealth.managedListingIsValid", operation: { try JSONDecoder().decode([String: Entry].self, from: body) }) else { return false }
        return devices.allSatisfy { key, entry in
            var address = in6_addr()
            let host = entry.address.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
            return !key.isEmpty && inet_pton(AF_INET6, host, &address) == 1 && (1...65_535).contains(entry.port)
        }
    }

    static func detect(installed: Bool, managed: Bool, development: Bool) -> TunnelStatus {
        if managed { return .running }
        if installed { return .installedNotResponding }
        return development ? .development : .notInstalled
    }

    static func status() async -> TunnelStatus {
        let installed = TunnelInstallation.isInstalled
        if installed {
            let managed = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: managedSocketIsReachable(TunnelInstallation.socket))
                }
            }
            return detect(installed: true, managed: managed, development: false)
        }
        guard ProcessInfo.processInfo.environment["PARROT_DEV_TUNNELD"] == "1" else {
            return .notInstalled
        }
        return detect(installed: false, managed: false, development: await stockIsReachable())
    }

    private static func stockIsReachable() async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:49151/")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 0.75)
        request.setValue("0", forHTTPHeaderField: "X-Tunneld-Hops-Remaining")
        guard let (body, response) = await ParrotLog.optionalAsync(.tunnel, "TunnelHealth.stockIsReachable", operation: { try await session.data(for: request) }),
              let http = response as? HTTPURLResponse else { return false }
        return accepts(statusCode: http.statusCode, body: body)
    }

    static func managedSocketIsReachable(_ path: String, serverUID: uid_t = 0) -> Bool {
        var address = sockaddr_un()
        let pathBytes = path.utf8CString
        let offset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return false }
        let length = socklen_t(offset + pathBytes.count)
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            pathBytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        guard connected == 0 else { return false }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == serverUID else { return false }
        var noSignal: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0 else {
            return false
        }
        var request: UInt8 = 0x53 // S requests a snapshot without renewing the lease.
        var sent: Int
        repeat { sent = send(fd, &request, 1, 0) } while sent == -1 && errno == EINTR
        guard sent == 1 else { return false }

        let deadline = ContinuousClock.now + .milliseconds(750)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= 64 * 1024 {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            guard remaining.seconds >= 0, remaining.attoseconds > 0 else { return false }
            let timeout = max(1, Int32(remaining.attoseconds / 1_000_000_000_000_000))
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, timeout)
            if ready == -1 && errno == EINTR { continue }
            guard ready > 0 else { return false }
            let received = recv(fd, &buffer, buffer.count, 0)
            if received == 0 { return managedListingIsValid(data) }
            if received == -1 && (errno == EINTR || errno == EAGAIN) { continue }
            guard received > 0 else { return false }
            data.append(contentsOf: buffer.prefix(received))
        }
        return false
    }
}
#endif
