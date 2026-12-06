import Darwin
import Network
import SwiftUI

@MainActor
enum SetupVPN {
    static let confirmationKey = "setup.localDevVPNConfirmed"

    static func changes() -> AsyncStream<Bool> {
        let monitor = NWPathMonitor()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.yield(hasTunnel())
            monitor.pathUpdateHandler = { _ in continuation.yield(hasTunnel()) }
            monitor.start(queue: DispatchQueue(label: "app.parrot.vpn-status"))
            continuation.onTermination = { _ in monitor.cancel() }
        }
    }

    nonisolated private static func hasTunnel() -> Bool {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return false }
        defer { freeifaddrs(first) }

        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = interface.pointee
            let name = String(cString: entry.ifa_name)
            let upAndRunning = UInt32(IFF_UP | IFF_RUNNING)
            guard entry.ifa_flags & upAndRunning == upAndRunning,
                  entry.ifa_addr?.pointee.sa_family == UInt8(AF_INET) else { continue }
            if ["utun", "tun", "tap", "ppp", "ipsec"].contains(where: name.hasPrefix) { return true }
        }
        return false
    }
}

struct SetupVPNStatus: View {
    @AppStorage(SetupVPN.confirmationKey) private var confirmed = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var detected = false

    var body: some View {
        LabeledContent("Loopback VPN", value: detected ? "VPN detected" : confirmed ? "Confirmed by you" : "Not detected")
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                for await value in SetupVPN.changes() { detected = value }
            }
    }
}
