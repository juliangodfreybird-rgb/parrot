import Darwin
import Foundation
import OSLog
import ServiceManagement

enum TunnelServiceState: Equatable {
    case needsRegistration
    case awaitingApproval
    case eligible

    init(_ status: SMAppService.Status) {
        switch status {
        case .notRegistered, .notFound: self = .needsRegistration
        case .requiresApproval: self = .awaitingApproval
        case .enabled: self = .eligible
        @unknown default: self = .needsRegistration
        }
    }
}

public actor TunnelManager: TunnelProvider {
    public private(set) var status: TunnelStatus = .notInstalled
    public nonisolated let statusUpdates: AsyncStream<TunnelStatus>

    private static let plistName = "app.parrot.tunneld.plist"
    private static let logger = Logger(subsystem: "app.parrot.Parrot", category: "Tunnel")
    private static let readinessError = ParrotError(
        code: "tunnel_start_failed",
        message: "The iPhone tunnel didn't respond. Check that the development Python environment is set up, then try again."
    )

    private let updates: AsyncStream<TunnelStatus>.Continuation
    private var startTask: Task<Result<Void, ParrotError>, Never>?
    private var approvalTask: Task<Void, Never>?
    private var fallback: TunnelFallback?

    public init() {
        (statusUpdates, updates) = AsyncStream.makeStream()
    }

    deinit {
        approvalTask?.cancel()
        fallback?.discard()
        updates.finish()
    }

    public func start() async throws(ParrotError) {
        if let startTask { return try await startTask.value.get() }
        guard approvalTask == nil else { return }
        let task = Task { await self.startOnce() }
        startTask = task
        try await task.value.get()
    }

    public func recheckHealth() async {
        let reported = status
        guard reported == .running || reported == .runningWithPasswordFallback, startTask == nil else { return }
        if await !TunnelHealth.isReachable(), status == reported, startTask == nil {
            publish(.failed(Self.readinessError))
        }
    }

    public func stop() async {
        guard let session = fallback else { return }
        fallback = nil
        session.requestStop()
        publish(.notInstalled)
        try? await Task.sleep(for: .milliseconds(350))
        session.discard()
    }

    public nonisolated func openApprovalSettings() {
        Task { @MainActor in
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    private func publish(_ value: TunnelStatus) {
        guard status != value else { return }
        status = value
        updates.yield(value)
    }

    private func startOnce() async -> Result<Void, ParrotError> {
        defer { startTask = nil }
        do {
            try await ensureRunning()
            return .success(())
        } catch {
            publish(.failed(error))
            return .failure(error)
        }
    }

    private func ensureRunning() async throws(ParrotError) {
        let existingFallback = fallback
        let reachable = await TunnelHealth.isReachable()
        guard existingFallback == fallback else { return }
        if reachable {
            publish(existingFallback == nil ? .running : .runningWithPasswordFallback)
            return
        }

        publish(.starting)
        if let existingFallback {
            try await waitForFallback(existingFallback)
            return
        }

        let service = SMAppService.daemon(plistName: Self.plistName)
        if TunnelServiceState(service.status) == .needsRegistration {
            do {
                try service.register()
            } catch {
                Self.logger.info("Tunnel daemon registration failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        switch TunnelServiceState(service.status) {
        case .eligible:
            if await TunnelHealth.waitUntilReachable() {
                publish(.running)
            } else if TunnelServiceState(service.status) == .awaitingApproval {
                monitorApproval()
            } else {
                throw Self.readinessError
            }
        case .awaitingApproval:
            monitorApproval()
        case .needsRegistration:
            try await startFallback()
        }
    }

    private func monitorApproval() {
        publish(.awaitingApproval)
        approvalTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, await self?.pollApproval() == true else { return }
            }
        }
    }

    private func pollApproval() async -> Bool {
        if await TunnelHealth.isReachable() {
            publish(.running)
            approvalTask = nil
            return false
        }

        let service = SMAppService.daemon(plistName: Self.plistName)
        switch TunnelServiceState(service.status) {
        case .awaitingApproval:
            return true
        case .eligible:
            publish(.starting)
            if await TunnelHealth.waitUntilReachable() {
                publish(.running)
            } else if TunnelServiceState(service.status) == .awaitingApproval {
                publish(.awaitingApproval)
                return true
            } else {
                publish(.failed(Self.readinessError))
            }
        case .needsRegistration:
            publish(.failed(ParrotError(code: "tunnel_approval_unavailable",
                                        message: "macOS no longer lists the tunnel helper. Try starting the tunnel again.")))
        }
        approvalTask = nil
        return false
    }

    private func startFallback() async throws(ParrotError) {
        let bundle = Bundle.main.bundleURL
        let helper = bundle.appendingPathComponent("Contents/MacOS/parrot-tunnel-helper").path
        let plist = bundle.appendingPathComponent("Contents/Library/LaunchDaemons/\(Self.plistName)")
        struct DaemonConfiguration: Decodable {
            let ProgramArguments: [String]
        }
        guard FileManager.default.isExecutableFile(atPath: helper),
              let data = try? Data(contentsOf: plist),
              let configuration = try? PropertyListDecoder().decode(DaemonConfiguration.self, from: data),
              configuration.ProgramArguments.count == 2,
              let python = configuration.ProgramArguments.last, python.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: python) else {
            throw ParrotError(code: "tunnel_helper_missing",
                              message: "The tunnel helper or its development Python interpreter is missing. Set up the Python environment and rebuild Parrot.")
        }

        let pid = getpid()
        guard let startTime = TunnelFallback.processStartTime(pid: pid) else {
            throw ParrotError(code: "tunnel_session_failed",
                              message: "Parrot couldn't identify its process for tunnel cleanup. Try reopening Parrot.")
        }

        let session = try TunnelFallback.makeSession()
        fallback = session
        let command = TunnelFallback.elevatedCommand(
            helper: helper, python: python, directory: session.directory.path, pid: pid, startTime: startTime,
            tunnelOptions: ["--usb", "--no-wifi", "--no-usbmux", "--no-mobdev2"]
        )
        let error = await TunnelFallback.authorize(command: command)
        guard fallback == session else { return }
        if let error {
            fallback = nil
            session.discard()
            throw error
        }
        try await waitForFallback(session)
    }

    private func waitForFallback(_ session: TunnelFallback) async throws(ParrotError) {
        let reachable = await TunnelHealth.waitUntilReachable()
        guard fallback == session else { return }
        if reachable {
            publish(.runningWithPasswordFallback)
        } else {
            fallback = nil
            session.discard()
            throw Self.readinessError
        }
    }
}
