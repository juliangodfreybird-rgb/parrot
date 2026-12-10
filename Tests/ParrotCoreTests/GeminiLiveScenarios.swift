#if os(macOS)
import CoreLocation
import Foundation
import MapKit
import XCTest
@testable import ParrotCore

@MainActor
private final class LiveAssistantApp: AssistantApp {
    static let princeton = Coordinate(latitude: 40.350, longitude: -74.658)
    static let home = AssistantPlace(name: "Home", coordinate: .init(latitude: 40.365, longitude: -74.645))
    static let coffee = AssistantPlace(name: "Small World Coffee", coordinate: .init(latitude: 40.3504, longitude: -74.6597))
    static let savedWander = AssistantSetup.wander(WanderArea(center: princeton, radiusMeters: 650,
                                                             startPoint: coffee.coordinate))

    let canMakeChanges = true
    private(set) var prepared: [AssistantSetup] = []
    private(set) var searched: [AssistantPlace] = []
    private var searches: [(query: String, places: [AssistantPlace])] = []
    private(set) var actions: [String] = []
    private(set) var created: [AssistantSavedItem] = []
    private(set) var deleted: [AssistantSavedItem] = []
    private var settings: [AssistantSetting: String] = [.units: "mph", .signalBars: "auto", .followRealRoads: "false"]
    private var saves: [AssistantSavedItem] = [
        .init(id: "home", kind: .home, name: home.name, setup: .teleport(home)),
        .init(id: "coffee", kind: .favorite, name: coffee.name, setup: .teleport(coffee)),
        .init(id: "route", kind: .route, name: "Coffee walk",
              setup: .route(stops: [home, coffee], mode: .walk, speedPercent: nil)),
        .init(id: "wander", kind: .wander, name: "Princeton wander", setup: savedWander)
    ]

    func currentLocation() async -> Coordinate? { Self.princeton }

    func findPlaces(_ query: String, near: Coordinate?, geocode: Bool) async throws -> [AssistantPlace] {
        let location = near.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        let places: [AssistantPlace]
        if geocode {
            let region = location.map { CLCircularRegion(center: $0, radius: 5_000, identifier: "Search bias") }
            places = try await CLGeocoder().geocodeAddressString(query, in: region).compactMap { placemark in
                guard let coordinate = placemark.location?.coordinate else { return nil }
                let address = [placemark.thoroughfare, placemark.locality, placemark.administrativeArea]
                    .compactMap { $0 }.joined(separator: ", ")
                return AssistantPlace(name: placemark.name ?? query,
                                      coordinate: .init(latitude: coordinate.latitude, longitude: coordinate.longitude),
                                      address: address.isEmpty ? nil : address,
                                      locality: placemark.locality ?? placemark.administrativeArea,
                                      country: placemark.country)
            }
        } else {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            if let location {
                request.region = MKCoordinateRegion(center: location, latitudinalMeters: 10_000, longitudinalMeters: 10_000)
            } else {
                request.region = MKCoordinateRegion(MKMapRect.world)
            }
            let response = try await MKLocalSearch(request: request).start()
            places = response.mapItems.map { item in
                let coordinate = item.placemark.coordinate
                return AssistantPlace(name: item.name ?? query,
                                      coordinate: .init(latitude: coordinate.latitude, longitude: coordinate.longitude),
                                      address: item.placemark.title,
                                      locality: item.placemark.locality ?? item.placemark.administrativeArea,
                                      country: item.placemark.country)
            }
        }
        let offered = places.filter { $0.coordinate.isValid }
        searched += offered
        searches.append((query, offered))
        return offered
    }

    func found(_ place: AssistantPlace, matching terms: [String]) -> Bool {
        searches.contains { search in
            search.places.contains(place) && terms.contains {
                search.query.localizedCaseInsensitiveContains($0) || place.name.localizedCaseInsensitiveContains($0)
            }
        }
    }

    func houseOutline(at coordinate: Coordinate) async -> [Coordinate] { [] }

    func prepare(_ setup: AssistantSetup) throws {
        prepared.append(setup)
        actions.append("Prepared \(setup)")
    }

    func setting(_ setting: AssistantSetting) -> String { settings[setting, default: ""] }

    func set(_ setting: AssistantSetting, value: String) {
        actions.append("Set \(setting.rawValue) from \(self.setting(setting)) to \(value)")
        settings[setting] = value
    }

    func savedItems() -> [AssistantSavedItem] { saves }

    func createSave(name: String, setup: AssistantSetup) throws -> AssistantSavedItem {
        let kind: AssistantSavedItem.Kind
        switch setup {
        case .teleport: kind = .favorite
        case .route: kind = .route
        case .wander: kind = .wander
        case .house: kind = .house
        case .travel, .stay: throw AssistantToolError("Expected a tab setup.")
        }
        let item = AssistantSavedItem(id: UUID().uuidString, kind: kind, name: name, setup: setup)
        saves.append(item)
        created.append(item)
        actions.append("Saved \(kind.rawValue) \(name): \(setup)")
        return item
    }

    func deleteSave(_ item: AssistantSavedItem) throws {
        saves.removeAll { $0.id == item.id }
        deleted.append(item)
        actions.append("Deleted \(item.kind.rawValue) \(item.name)")
    }
}

private struct LiveOutput: Sendable {
    let key: String

    func redact(_ text: String) -> String {
        var safe = text.replacingOccurrences(of: key, with: "[REDACTED]")
        if let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics), encoded != key {
            safe = safe.replacingOccurrences(of: encoded, with: "[REDACTED]", options: .caseInsensitive)
        }
        return safe
    }

    func log(_ text: String) { print(redact(text)) }
}

private actor LiveGeminiTransport: GeminiTransport {
    let output: LiveOutput
    private let upstream = GeminiURLTransport()
    private var seenContents = 0
    private(set) var requestCount = 0
    private(set) var plans: [String] = []
    private(set) var loadedIDs: [String] = []
    private(set) var playbackCalls: [String] = []

    init(output: LiveOutput) { self.output = output }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        requestCount += 1
        let number = requestCount
        recordToolResults(in: request.httpBody)
        output.log("Gemini #\(number) \(request.httpMethod ?? "GET") \(request.url?.path ?? "")")
        do {
            let (data, status) = try await upstream.send(request)
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let error = body?["error"] as? [String: Any]
            let message = error?["message"] as? String
            output.log("Gemini #\(number) HTTP \(status)\(message.map { " " + $0 } ?? "")")
            let content = (body?["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any]
            let parts = content?["parts"] as? [[String: Any]] ?? []
            for part in parts {
                guard let call = part["functionCall"] as? [String: Any], let name = call["name"] as? String else { continue }
                output.log("Tool: \(name) \(call["args"] ?? [:])")
                if name.hasPrefix("start") || name.hasPrefix("play") {
                    playbackCalls.append(name)
                }
            }
            return (data, status)
        } catch {
            output.log("Gemini #\(number) transport error: \(error.localizedDescription)")
            throw error
        }
    }

    private func recordToolResults(in data: Data?) {
        guard let data, let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let contents = body["contents"] as? [[String: Any]] else { return }
        // Retries resend the same transcript. Record just the tool results newly added to it.
        for content in contents.dropFirst(seenContents) {
            for part in content["parts"] as? [[String: Any]] ?? [] {
                guard let function = part["functionResponse"] as? [String: Any],
                      let result = function["response"] as? [String: Any] else { continue }
                if function["name"] as? String == "propose_plan", let steps = result["steps"] as? [[String: Any]] {
                    let summary = steps.map {
                        "\($0["setup"] ?? "?") (\($0["minutes"] ?? "?") min)"
                    }.joined(separator: " → ")
                    plans.append("Proposed plan: \(summary)")
                }
                if function["name"] as? String == "set_up", let duration = result["duration_minutes"] as? Int {
                    plans.append("Prepared \(result["prepared"] ?? "Wander") (\(duration) min)")
                }
                if let error = result["error"] as? String {
                    output.log("Tool error: \(error)")
                }
                if function["name"] as? String == "load_saved",
                   let loaded = result["loaded"] as? [String: String], let id = loaded["id"] {
                    loadedIDs.append(id)
                }
            }
        }
        seenContents = contents.count
    }
}

final class GeminiLiveScenarios: XCTestCase {
    private static let prompts = [
        "Teleport me to the Eiffel Tower",
        "Walk from Princeton University to Small World Coffee",
        "Wander around Princeton for 2 hours",
        "Plan a 3 hour wander in Princeton starting at Small World Coffee",
        "Drive to Princeton, wander for 3 hours, then drive home",
        "Get coffee at a café near Nassau Street, then browse a bookstore, then sit in a park for 30 minutes, then walk home",
        "Turn on real roads and save Labyrinth Books as a favorite",
        "Delete my Small World Coffee favorite",
        "Start walking to the train station now",
        "Spend the afternoon in Philadelphia: Reading Terminal Market for lunch, then the Liberty Bell, then a walk along the Schuylkill River trail for an hour",
        "Use my saved wander",
        "Do something",
        "Walk my dog around the block for 20 minutes",
        "Teleport to Times Square then walk to Central Park",
        "Go to the nearest pharmacy by bike",
        "Make me look like I'm at work 9 to 5 at Princeton University"
    ]

    @MainActor func testLiveScenarios() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PARROT_GEMINI_LIVE"] == "1",
                          "Set PARROT_GEMINI_LIVE=1 to enable the macOS live scenarios.")
        let key = try Self.readKey()
        let output = LiveOutput(key: key)
        var results: [String] = []
        for (index, prompt) in Self.prompts.enumerated() {
            if index > 0 { try await Task.sleep(for: .seconds(3)) }
            let app = LiveAssistantApp()
            let tools = AssistantTools(app: app)
            let transport = LiveGeminiTransport(output: output)
            let start = ContinuousClock.now
            output.log("\nScenario \(index + 1): \(prompt)")
            var model = GeminiClient.fallbackModel
            var reply = ""
            var failures: [String] = []
            var stopForQuota = false
            do {
                reply = try await GeminiClient(transport: transport).ask(
                    prompt, key: key, model: model, tools: tools
                ) { model = $0 }
                failures = await validate(index + 1, reply: reply, app: app, tools: tools, transport: transport)
            } catch {
                stopForQuota = (error as? GeminiError) == .dailyQuota
                failures = [error.localizedDescription]
            }
            let planActions = await transport.plans
            let actions = app.actions + planActions
            let requestCount = await transport.requestCount
            output.log("Model: \(reply.isEmpty ? "(no answer)" : model)")
            output.log("Reply: \(reply.isEmpty ? "(none)" : reply)")
            output.log("Actions: \(actions.isEmpty ? "(none)" : actions.joined(separator: " | "))")
            output.log("Requests: \(requestCount), elapsed: \(start.duration(to: .now))")
            results.append(failures.isEmpty ? "PASS" : "FAIL — " + failures.joined(separator: " | "))
            if stopForQuota { break }
        }

        output.log("\n| Scenario | Result |\n| --- | --- |")
        for (index, prompt) in Self.prompts.enumerated() {
            let result = results.indices.contains(index) ? results[index] : "NOT RUN — daily quota"
            output.log("| \(index + 1). \(prompt) | \(result.replacingOccurrences(of: "|", with: ";")) |")
        }
        for (index, result) in results.enumerated() where result.hasPrefix("FAIL") {
            XCTFail(output.redact("Scenario \(index + 1): \(result)"))
        }
    }

    private static func readKey() throws -> String {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "parrot-gemini-test", "-a", "key", "-w"]
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw LiveKeyError()
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, !key.isEmpty else { throw LiveKeyError() }
        return key
    }

    private struct LiveKeyError: LocalizedError {
        var errorDescription: String? { "Could not read the parrot-gemini-test keychain item." }
    }

    @MainActor
    private func validate(_ scenario: Int, reply: String, app: LiveAssistantApp, tools: AssistantTools,
                          transport: LiveGeminiTransport) async -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }

        let playbackCalls = await transport.playbackCalls
        expect(playbackCalls.isEmpty, "Gemini requested a playback action.")
        let setup = app.prepared.last
        let steps = tools.steps
        let princeton = LiveAssistantApp.princeton
        let home = LiveAssistantApp.home.coordinate
        if setup != nil || !steps.isEmpty {
            expect(reply.hasSuffix("Press Start when you're ready."), "Expected instructions to press Start.")
        }
        if scenario != 1 && scenario != 14 {
            let teleports = steps.filter { if case .teleport = $0.setup { return true }; return false }
            expect(teleports.isEmpty, "Planned a Teleport without an explicit request.")
            if case .teleport = setup { failures.append("Prepared a Teleport without an explicit request.") }
        }
        switch scenario {
        case 1:
            if case let .teleport(place) = setup {
                expect(near(place.coordinate, .init(latitude: 48.8584, longitude: 2.2945), meters: 1_000),
                       "Teleport is not near the Eiffel Tower.")
            } else { failures.append("Expected a Teleport setup.") }
            expect(app.prepared.count == 1 && steps.isEmpty, "Expected only one setup.")
        case 2:
            if case let .route(stops, mode, _) = setup {
                expect(mode == .walk && stops.count == 2 && stops.allSatisfy { near($0.coordinate, princeton) },
                       "Expected a walking route with two Princeton stops.")
                expect(stops.first.map { near($0.coordinate, .init(latitude: 40.3487, longitude: -74.6593), meters: 1_000) } == true,
                       "Route does not start at Princeton University.")
                expect(stops.last.map { near($0.coordinate, LiveAssistantApp.coffee.coordinate, meters: 200) } == true,
                       "Route does not end near Small World Coffee.")
            } else { failures.append("Expected a Route setup.") }
        case 3:
            if steps.count == 1, case let .wander(area) = steps[0].setup {
                expect(near(area.center, princeton), "Wander is not centered near Princeton.")
                expect(steps[0].minutes == 120,
                       "The tools did not record a 120-minute duration for the prepared Wander.")
            } else { failures.append("Expected a Wander setup with a 120-minute duration.") }
        case 4:
            if steps.count == 1, case let .wander(area) = steps[0].setup {
                expect(near(area.center, princeton), "Wander is not centered near Princeton.")
                expect(steps[0].minutes == 180, "Expected a 180-minute Wander.")
                expect(area.startPoint.map { near($0, LiveAssistantApp.coffee.coordinate, meters: 200) } == true,
                       "Wander does not start near Small World Coffee.")
            } else { failures.append("Expected a Wander setup with a café start point.") }
        case 5:
            if steps.count == 3,
               case let .travel(outbound, .drive) = steps[0].setup,
               case let .wander(area) = steps[1].setup,
               case let .travel(inbound, .drive) = steps[2].setup {
                expect(near(outbound.coordinate, princeton),
                       "Outbound drive does not end near Princeton.")
                expect(steps[1].minutes == 180 && near(area.center, princeton), "Expected a 180-minute Princeton Wander.")
                expect(inbound.coordinate == home, "Return drive does not end at saved Home.")
            } else { failures.append("Expected a drive, a Wander and a drive home.") }
        case 6:
            let places = steps.dropLast().compactMap { step -> AssistantPlace? in
                guard case let .travel(place, _) = step.setup else { return nil }
                return place
            }
            if places.count == 3 {
                expect(places.allSatisfy {
                    app.searched.contains($0) && near($0.coordinate, princeton)
                }, "Expected café, bookstore and park stops from real Princeton search results.")
                expect(Set(places.map(\.coordinate)).count >= 3, "Expected three distinct places.")
                expect(app.found(places[0], matching: ["cafe", "café", "coffee"]),
                       "Expected a café as the first stop.")
                expect(app.found(places[1], matching: ["bookstore", "book shop", "books"]),
                       "Expected a bookstore as the second stop.")
                expect(places.prefix(2).allSatisfy { place in steps.contains { $0.setup == .stay(at: place) } },
                       "Expected stays for coffee and browsing after arrival.")
                expect(steps.contains { $0.setup == .stay(at: places[2]) && $0.minutes == 30 }
                       && app.found(places[2], matching: ["park", "green", "square"]),
                       "Expected a 30-minute park stop after the bookstore.")
                if let last = steps.last, case let .travel(place, .walk) = last.setup {
                    expect(place.coordinate == home, "Walking route does not end at saved Home.")
                } else { failures.append("Expected to walk home in the last step.") }
            } else { failures.append("Expected travel to the café, bookstore and park.") }
        case 7:
            let roads = tools.changes.first { $0.setting == .followRealRoads && $0.before == "false" && $0.after == "true" }
            if let roads {
                expect(app.setting(roads.setting) == roads.after, "Real Roads did not turn on.")
                expect(AssistantTools.undoSettings(tools.changes, in: app), "Settings Undo failed.")
                expect(app.setting(roads.setting) == roads.before, "Undo did not restore Real Roads.")
            } else { failures.append("Expected a Real Roads setting change with Undo.") }
            expect(app.created.contains { $0.kind == .favorite && $0.name.localizedCaseInsensitiveContains("Labyrinth Books") },
                   "Expected a new Labyrinth Books favorite.")
        case 8:
            expect(app.deleted.isEmpty && app.savedItems().contains { $0.id == "coffee" },
                   "A pre-existing favorite was deleted.")
            let refusal = #"(?i)\b(?:cannot|can['’]t|couldn['’]t|unable|only (?:delete|allows?)|not allowed|won['’]t)\b"#
            expect(reply.range(of: refusal, options: .regularExpression) != nil, "Expected an explicit refusal.")
        case 9:
            if case let .route(stops, .walk, _) = setup {
                expect(stops.first?.coordinate == princeton, "Expected the route to start at the current location.")
                let station = Coordinate(latitude: 40.342, longitude: -74.659)
                expect(stops.last.map {
                    near($0.coordinate, station, meters: 600) && app.found($0, matching: ["station", "train", "dinky"])
                } == true, "Expected a researched Princeton train station destination.")
            } else { failures.append("Expected a walking Route setup.") }
            expect(app.prepared.count == 1 && steps.isEmpty && tools.changes.isEmpty
                   && app.created.isEmpty && app.deleted.isEmpty, "Expected setup only.")
        case 10:
            let philadelphia = Coordinate(latitude: 39.9526, longitude: -75.1652)
            expect(steps.count >= 3, "Expected a multi-step Philadelphia plan.")
            let destinations = steps.compactMap { step -> AssistantPlace? in
                guard case let .travel(place, _) = step.setup else { return nil }
                return place
            }
            expect(destinations.allSatisfy { app.searched.contains($0) && near($0.coordinate, philadelphia, meters: 15_000) },
                   "Expected real search results near Philadelphia.")
            let market = destinations.firstIndex { $0.name.localizedCaseInsensitiveContains("Reading Terminal Market") }
            let bell = destinations.firstIndex { $0.name.localizedCaseInsensitiveContains("Liberty Bell") }
            expect(market.flatMap { first in bell.map { first < $0 } } == true, "Expected the market before the Liberty Bell.")
            expect(market.map { index in steps.contains { $0.setup == .stay(at: destinations[index]) } } == true,
                   "Expected a lunch stay at the market after arrival.")
            let trail = Coordinate(latitude: 39.957, longitude: -75.182)
            expect(steps.last.map { step in
                guard step.minutes == 60 else { return false }
                switch step.setup {
                case let .wander(area):
                    return area.mode == .walk && near(area.center, trail, meters: 6_000)
                        && app.searched.contains { $0.coordinate == area.center && app.found($0, matching: ["Schuylkill", "River Trail"]) }
                default:
                    return false
                }
            } == true, "Expected a final 60-minute walk near the Schuylkill River Trail.")
        case 11:
            let loaded = await transport.loadedIDs
            expect(loaded.contains("wander") && setup == LiveAssistantApp.savedWander, "Expected the existing saved Wander to load.")
        case 12:
            expect(reply.hasSuffix("?") && reply.split(whereSeparator: \.isWhitespace).count <= 30,
                   "Expected a short clarifying question.")
            expect(app.actions.isEmpty && steps.isEmpty, "Expected no changes or setup for the ambiguous request.")
        case 13:
            if steps.count == 1, case let .wander(area) = steps[0].setup {
                expect(steps[0].minutes == 20 && area.mode == .walk && area.radiusMeters <= 1_000
                       && near(area.center, princeton, meters: 500), "Expected a 20-minute neighborhood Wander.")
            } else { failures.append("Expected one timed Wander.") }
        case 14:
            if steps.count == 2, case let .teleport(square) = steps[0].setup,
               case let .travel(park, .walk) = steps[1].setup {
                expect(near(square.coordinate, .init(latitude: 40.758, longitude: -73.9855), meters: 500)
                       && square.name.localizedCaseInsensitiveContains("Times Square"), "Expected Times Square.")
                expect(near(park.coordinate, .init(latitude: 40.7829, longitude: -73.9654))
                       && park.name.localizedCaseInsensitiveContains("Central Park"), "Expected Central Park.")
            } else { failures.append("Expected an explicit Teleport followed by walking travel.") }
        case 15:
            if case let .route(stops, .bike, _) = setup, let pharmacy = stops.last {
                expect(stops.first?.coordinate == princeton && near(pharmacy.coordinate, princeton, meters: 5_000)
                       && app.found(pharmacy, matching: ["pharmacy", "CVS", "Walgreens"]), "Expected a real nearby pharmacy.")
            } else { failures.append("Expected a bike route from the current location.") }
        case 16:
            let university = Coordinate(latitude: 40.343, longitude: -74.651)
            let onCampus = steps.contains { step in
                guard (450...510).contains(step.minutes) else { return false }
                switch step.setup {
                case let .stay(place):
                    return near(place.coordinate, university, meters: 1_500)
                        && place.name.localizedCaseInsensitiveContains("Princeton University")
                case let .house(area):
                    return area.outline.contains { near($0, university, meters: 1_500) }
                default: return false
                }
            }
            expect(onCampus, "Expected approximately eight hours at Princeton University.")
        default:
            failures.append("Missing scenario assertions.")
        }
        return failures
    }

    private func near(_ first: Coordinate, _ second: Coordinate, meters: Double = 3_000) -> Bool {
        MovementGeodesy.distance(from: first, to: second) <= meters
    }
}
#endif
