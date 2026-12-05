import Foundation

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
              let devices = try? JSONDecoder().decode([String: [Entry]].self, from: body) else {
            return false
        }
        return devices.values.flatMap { $0 }.allSatisfy {
            !$0.address.isEmpty && (1...65_535).contains($0.port)
        }
    }

    static func isReachable() async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:49151/")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 0.75)
        request.setValue("0", forHTTPHeaderField: "X-Tunneld-Hops-Remaining")
        guard let (body, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return accepts(statusCode: http.statusCode, body: body)
    }

    static func waitUntilReachable() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        while clock.now < deadline {
            if await isReachable() { return true }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return false
            }
        }
        return false
    }
}
