import Foundation
import Testing
@testable import ParrotCore

struct OverpassEndpointsTests {
    private static let hosts = OverpassEndpoints.urls.compactMap(\.host)
    private let area = StreetRequest(center: wanderCenter, radius: 150, mode: .walk)

    @Test(arguments: [
        (200, #"{"error":"Your queries are permanently banned"}"#),
        (403, #"{"error":"Access forbidden"}"#),
        (200, "<html><body>Temporary error page</body></html>"),
        (200, #"{"elements":[],"remark":"runtime error: out of memory"}"#),
        (200, #"{"elements":[],"remark":"query timeout"}"#),
    ])
    func triesSecondServerAfterFailure(_ failure: (Int, String)) async throws {
        let transport = OverpassFixture(failures: [Self.hosts[0]: failure])
        let lookup = try lookup(using: OverpassEndpoints(), transport: transport)
        #expect(await lookup.fetch(area) != nil)
        #expect(await transport.hosts == Array(Self.hosts.prefix(2)))
    }

    @Test func allFailuresReturnNilAndLogEveryAttemptAndSwitch() async throws {
        let transport = OverpassFixture(failures: Dictionary(uniqueKeysWithValues: Self.hosts.map {
            ($0, (503, #"{"error":"Service unavailable"}"#))
        }))
        let logs = OSLogCapture()
        let lookup = try lookup(using: OverpassEndpoints(), transport: transport)
        await ParrotLog.$sink.withValue(logs.append) {
            #expect(await lookup.fetch(area) == nil)
        }
        #expect(await transport.hosts == Self.hosts)
        let messages = logs.messages
        #expect(messages.filter { $0.contains("switching") }.count == 3)
        for host in Self.hosts {
            #expect(messages.contains {
                $0.contains("host=\(host)") && $0.contains("status=503")
                    && $0.contains("duration=") && $0.contains("bytes=") && $0.contains("Service unavailable")
            })
        }
        // All four hosts are cooling down. Only the earliest is tried.
        #expect(await lookup.fetch(area) == nil)
        #expect(await transport.hosts == Self.hosts + [Self.hosts[0]])
    }

    @Test func successiveRequestsAdvanceRoundRobin() async throws {
        let transport = OverpassFixture()
        let lookup = try lookup(using: OverpassEndpoints(), transport: transport)
        for _ in 0...Self.hosts.count { #expect(await lookup.fetch(area) != nil) }
        #expect(await transport.hosts == Self.hosts + [Self.hosts[0]])
    }

    @Test func bansSurviveRecreatingTheRotation() async throws {
        let suite = "app.parrot.overpass-test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let first = OverpassFixture(failures: [Self.hosts[0]: (200, #"{"error":"Permanently banned"}"#)])
        let lookup = try lookup(using: OverpassEndpoints(defaults: UserDefaults(suiteName: suite)), transport: first)
        #expect(await lookup.fetch(area) != nil)
        #expect(await first.hosts == Array(Self.hosts.prefix(2)))

        let newTransport = OverpassFixture()
        let reopened = try self.lookup(using: OverpassEndpoints(defaults: UserDefaults(suiteName: suite)),
                                       transport: newTransport)
        #expect(await reopened.fetch(area) != nil)
        #expect(await newTransport.hosts == [Self.hosts[1]])
    }

    private func lookup(using endpoints: OverpassEndpoints, transport: OverpassFixture) throws -> StreetLookup {
        let source = OverpassStreets(consent: .streetTestConsent(), endpoints: endpoints, transport: transport.load)
        return try #require(source.lookup())
    }
}

private actor OverpassFixture {
    private let failures: [String: (Int, String)]
    private(set) var hosts: [String] = []

    init(failures: [String: (Int, String)] = [:]) { self.failures = failures }

    func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let host = try #require(url.host)
        hosts.append(host)
        guard let (status, text) = failures[host] else { return StreetTransportFake.response(for: request) }
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(text.utf8), response)
    }
}

private final class OSLogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var messages: [String] { lock.withLock { entries } }

    func append(_ category: ParrotLog.Category, _ level: ParrotLog.Level, _ message: String) {
        if category == .network { lock.withLock { entries.append(message) } }
    }
}
