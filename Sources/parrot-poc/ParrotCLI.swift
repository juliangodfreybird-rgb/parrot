import Darwin
import Dispatch
import Foundation
import ParrotCore

@main
struct ParrotCLI {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] || arguments == ["-h"] {
            print(usage)
            return
        }

        let service = EngineLocationService()
        let logs = Task {
            for await event in service.events {
                if case .log(let message) = event { writeError(message) }
                if case .sessionLost(let udid, _, let reason) = event { writeError("\(udid) — \(reason)") }
                if case .engineStopped = event { writeError("The Parrot helper stopped.") }
            }
        }
        do {
            let (command, udid) = try parse(arguments)
            try await run(command, udid: udid, service: service)
            _ = await service.shutdown()
            await logs.value
        } catch {
            _ = await service.shutdown()
            await logs.value
            writeError(error.localizedDescription)
            exit(1)
        }
    }

    private static let usage = "Usage: parrot-poc [--udid <udid>] devices | status | mount | reveal-devmode | set <lat> <lon> | clear"

    private static func parse(_ arguments: [String]) throws -> (command: [String], udid: String?) {
        var command = arguments
        var udid: String?
        if let index = command.firstIndex(of: "--udid") {
            guard command.indices.contains(index + 1),
                  !command[index + 1].hasPrefix("-"), !command[index + 1].isEmpty
            else { throw UsageError(message: usage) }
            udid = command[index + 1]
            command.removeSubrange(index...(index + 1))
        }
        guard !command.contains("--udid") else { throw UsageError(message: usage) }
        return (command, udid)
    }

    private static func run(_ arguments: [String], udid: String?, service: EngineLocationService) async throws {
        switch arguments.first {
        case "devices" where arguments.count == 1:
            let phones = try await service.devices().filter { phone in
                udid.map { phone.udid.caseInsensitiveCompare($0) == .orderedSame } ?? true
            }
            if phones.isEmpty {
                print(udid == nil
                    ? "No iPhone found. Connect an iPhone by USB and unlock it."
                    : "The requested iPhone is not connected by USB.")
            }
            for phone in phones {
                print("\(phone.name) — iOS \(phone.iosVersion) — \(phone.udid)")
            }
        case "status" where arguments.count == 1:
            let target = try await selectPhone(udid, service: service)
            let status = try await service.readiness(udid: target)
            print("iPhone: \(status.phone.name) — \(status.phone.udid)")
            print("iOS: \(status.phone.iosVersion)")
            print("Paired and trusted: \(answer(status.paired))")
            print("Developer Mode enabled: \(answer(status.developerModeEnabled))")
            print("Developer disk image mounted: \(answer(status.developerToolsMounted))")
            print("Tunnel available: \(answer(status.tunnelAvailable))")
        case "mount" where arguments.count == 1:
            let target = try await selectPhone(udid, service: service)
            try await service.prepareDeveloperTools(udid: target) { fraction in
                if let fraction {
                    writeError("Preparing developer tools — \(Int(fraction * 100))%")
                } else {
                    writeError("Preparing developer tools…")
                }
            }
            print("Developer disk image is mounted.")
        case "reveal-devmode" where arguments.count == 1:
            let target = try await selectPhone(udid, service: service)
            try await service.revealDeveloperModeOption(udid: target)
            print("On your iPhone, open Settings > Privacy & Security > Developer Mode.")
        case "set" where arguments.count == 3:
            guard let lat = Double(arguments[1]), let lon = Double(arguments[2]) else {
                throw UsageError(message: "Enter a latitude from -90 to 90 and a longitude from -180 to 180.")
            }
            let coordinate = Coordinate(latitude: lat, longitude: lon)
            guard coordinate.isValid else {
                throw UsageError(message: "Enter a latitude from -90 to 90 and a longitude from -180 to 180.")
            }
            try await holdLocation(coordinate, udid: udid, service: service)
        case "clear" where arguments.count == 1:
            let target = try await selectPhone(udid, service: service)
            try await service.clearLocation(udid: target)
            print("Location simulation cleared.")
        default:
            throw UsageError(message: usage)
        }
    }

    private static func selectPhone(_ udid: String?, service: EngineLocationService) async throws(ParrotError) -> String {
        if let udid { return udid }
        guard let phone = try await service.devices().first else {
            throw ParrotError(code: "no_device", message: "No iPhone found. Connect an iPhone by USB and unlock it.")
        }
        return phone.udid
    }

    private static func holdLocation(
        _ coordinate: Coordinate, udid: String?, service: EngineLocationService
    ) async throws(ParrotError) {
        // Install before the first request so the child inherits SIGINT ignored.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let (signals, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        interrupt.setEventHandler { continuation.yield(()) }
        interrupt.resume()
        defer {
            interrupt.cancel()
            continuation.finish()
        }

        let target = try await selectPhone(udid, service: service)
        do throws(ParrotError) {
            _ = try await service.setLocation(coordinate, udid: target)
            print("Simulating \(coordinate.latitude), \(coordinate.longitude). Press Ctrl-C to restore your real location.")
            fflush(nil)
            var iterator = signals.makeAsyncIterator()
            _ = await iterator.next()
            try await service.clearLocation(udid: target)
            print("Location simulation cleared.")
        } catch {
            if await !service.shutdown(restoring: target) {
                writeError("Restart your iPhone to return to your real location.")
            }
            throw error
        }
    }

    private static func answer(_ value: Bool?) -> String {
        guard let value else { return "Unknown" }
        return value ? "Yes" : "No"
    }

    private static func writeError(_ message: String) {
        try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
    }

    private struct UsageError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
