#if os(macOS)
import Foundation

public actor TunnelManager: TunnelProvider {
    public private(set) var status: TunnelStatus = .notInstalled
    public var updateAvailable: Bool { TunnelInstallation.updateAvailable() }
    public nonisolated let statusUpdates: AsyncStream<TunnelStatus>

    private let updates: AsyncStream<TunnelStatus>.Continuation
    private let observe: @Sendable () async -> TunnelStatus
    private let install: @Sendable (TunnelInstaller.Action) async throws(ParrotError) -> Void
    private var changing = false
    private var healthRevision = 0

    public init() {
        self.init(observe: TunnelHealth.status, install: TunnelInstaller.run)
    }

    init(observe: @escaping @Sendable () async -> TunnelStatus,
         install: @escaping @Sendable (TunnelInstaller.Action) async throws(ParrotError) -> Void) {
        self.observe = observe
        self.install = install
        (statusUpdates, updates) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    deinit { updates.finish() }

    public func recheckHealth() async {
        guard !changing else { return }
        healthRevision += 1
        let revision = healthRevision
        let observed = await observe()
        if revision == healthRevision, !changing { publish(observed) }
    }

    public func start() async throws(ParrotError) { try await change(.install) }

    public func uninstall() async throws(ParrotError) { try await change(.uninstall) }

    private func change(_ action: TunnelInstaller.Action) async throws(ParrotError) {
        guard !changing else {
            throw ParrotLog.recorded(.tunnel, code: "tunnel_installer_busy", message: "The connection service is already being changed.")
        }
        ParrotLog.write(.tunnel, "Connection service action=\(action)")
        changing = true
        healthRevision += 1
        publish(.starting)
        defer { changing = false }
        do {
            try await install(action)
        } catch {
            ParrotLog.failure(.tunnel, "Connection service action failed", error)
            publish(await observe())
            throw error
        }

        var observed = await observe()
        if action == .install {
            let deadline = ContinuousClock.now + .seconds(12)
            while observed != .running, ContinuousClock.now < deadline, !Task.isCancelled {
                await ParrotLog.optionalAsync(.tunnel, "TunnelManager.change", operation: { try await Task.sleep(for: .milliseconds(250)) })
                observed = await observe()
            }
            guard observed == .running else {
                publish(observed)
                throw ParrotLog.recorded(.tunnel, code: "tunnel_not_responding",
                                  message: "The connection service isn’t responding. Try Repair in Parrot Settings.")
            }
        }
        publish(observed)
    }

    private func publish(_ value: TunnelStatus) {
        guard status != value else { return }
        ParrotLog.write(.tunnel, "Connection service status=\(value)")
        status = value
        updates.yield(value)
    }
}
#endif
