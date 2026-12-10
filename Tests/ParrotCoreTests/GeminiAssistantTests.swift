import Foundation
import os
import XCTest
@testable import ParrotCore

private actor ScriptedGemini: GeminiTransport {
    private let replies: [(String, Int)]
    private let timeouts: Set<Int>
    private let transform: @Sendable (String, URLRequest) throws -> String
    private var nextReply = 0
    private(set) var requests: [URLRequest] = []

    init(_ replies: [(String, Int)], timeouts: Set<Int> = [],
         transform: @escaping @Sendable (String, URLRequest) throws -> String = { body, _ in body }) {
        self.replies = replies
        self.timeouts = timeouts
        self.transform = transform
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let index = requests.count
        requests.append(request)
        if timeouts.contains(index) { throw URLError(.timedOut) }
        guard replies.indices.contains(nextReply) else { throw URLError(.badServerResponse) }
        let (body, status) = replies[nextReply]
        nextReply += 1
        return (Data(try transform(body, request).utf8), status)
    }
}

@MainActor
private final class GeminiTestClock {
    private(set) var now = ContinuousClock.now
    private(set) var waits: [Duration] = []

    func sleep(_ duration: Duration) async throws {
        waits.append(duration)
        now = now.advanced(by: duration)
    }

    func client(_ transport: any GeminiTransport) -> GeminiClient {
        GeminiClient(transport: transport, now: { self.now }, sleep: sleep)
    }
}

@MainActor
private final class AssistantAppStub: AssistantApp {
    let cafe = AssistantPlace(name: "Cafe", coordinate: .init(latitude: 47.612345, longitude: -122.324567),
                              openingHours: "Mo-Fr 08:00-17:00")
    var canMakeChanges = true
    var prepared: [AssistantSetup] = []
    var saves: [AssistantSavedItem] = []
    var deletions: [String] = []
    var settings: [AssistantSetting: String] = [.units: "mph", .signalBars: "auto", .followRealRoads: "unset"]
    var location: Coordinate? = .init(latitude: 47.61, longitude: -122.32)
    var searches: [(query: String, near: Coordinate?, geocode: Bool)] = []
    var searchResults: ((String, Coordinate?, Bool) throws -> [AssistantPlace])?

    func currentLocation() async -> Coordinate? { location }
    func findPlaces(_ query: String, near: Coordinate?, geocode: Bool) async throws -> [AssistantPlace] {
        searches.append((query, near, geocode))
        return try searchResults?(query, near, geocode) ?? [cafe]
    }
    func houseOutline(at coordinate: Coordinate) async -> [Coordinate] { [] }
    func prepare(_ setup: AssistantSetup) throws { prepared.append(setup) }
    func setting(_ setting: AssistantSetting) -> String { settings[setting, default: ""] }
    func set(_ setting: AssistantSetting, value: String) { settings[setting] = value }
    func savedItems() -> [AssistantSavedItem] { saves }

    func createSave(name: String, setup: AssistantSetup) throws -> AssistantSavedItem {
        let item = AssistantSavedItem(id: UUID().uuidString, kind: .favorite, name: name, setup: setup)
        saves.append(item)
        return item
    }

    func deleteSave(_ item: AssistantSavedItem) throws {
        deletions.append(item.id)
        saves.removeAll { $0.id == item.id }
    }
}

final class GeminiAssistantTests: XCTestCase {
    private static let answer = #"{"candidates":[{"content":{"parts":[{"text":"I found a cafe."}]}}]}"#
    private static let settingsCall = #"{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"list_settings"}}]}}]}"#

    @MainActor func testValidationUsesOneHeaderAuthenticatedModelsRequest() async throws {
        let transport = ScriptedGemini([(
            """
            {"models":[
              {"name":"models/gemini-2.9-flash","supportedGenerationMethods":["generateContent"]},
              {"name":"models/gemini-2.10-flash","supportedGenerationMethods":["generateContent"]},
              {"name":"models/gemini-3.5-flash-preview","supportedGenerationMethods":["generateContent"]},
              {"name":"models/gemini-5-flash","supportedGenerationMethods":["embedContent"]},
              {"name":"models/gemini-6-pro","supportedGenerationMethods":["generateContent"]}
            ]}
            """, 200
        )])
        let model = try await GeminiClient(transport: transport).validateKey("secret-key")
        XCTAssertEqual(model, "gemini-2.10-flash")
        XCTAssertEqual(GeminiClient.pickModel([]), GeminiClient.fallbackModel)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.timeoutInterval, 60)
        XCTAssertEqual(request.url?.path, "/v1beta/models")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "secret-key")
        XCTAssertFalse(request.url?.absoluteString.contains("secret-key") ?? true)
    }

    @MainActor func testPickModelPrefersAliasesAndOrdersStableFlashAndLiteSeparately() {
        let expected = [
            "gemini-flash-lite-latest", "gemini-3.10-flash-lite", "gemini-3.9-flash-lite",
            "gemini-flash-latest", "gemini-3.10-flash", "gemini-3.9-flash"
        ]
        let excluded = [
            "gemini-9-flash-preview", "gemini-9-flash-exp", "gemini-9-flash-image", "gemini-9-flash-tts",
            "gemini-9-flash-audio", "gemini-9-flash-live", "gemini-9-flash-omni", "gemini-9-pro",
            "gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-2.0-flash-001", "gemini-2.0-flash-lite"
        ]
        for start in expected.indices {
            let ids = Array(expected[start...].reversed()) + excluded
            let models = ids.map { ["name": "models/\($0)", "supportedGenerationMethods": ["generateContent"]] }
            XCTAssertEqual(GeminiClient.pickModel(models), expected[start])
        }
        XCTAssertEqual(GeminiClient.pickModel(excluded.map {
            ["name": "models/\($0)", "supportedGenerationMethods": ["generateContent"]]
        }), GeminiClient.fallbackModel)
    }

    @MainActor func testRetiredAndNonLitePersistedModelsStartAtLiteAlias() async throws {
        for model in ["gemini-flash-latest", "gemini-3.8-flash", "gemini-2.5-flash", "gemini-2.0-flash-lite-001",
                      "gemini-9-flash-preview", "other-model"] {
            let transport = ScriptedGemini([(Self.answer, 200)])
            var changes: [String] = []
            _ = try await GeminiTestClock().client(transport).ask(
                "Find a cafe", key: "test-key", model: model, tools: AssistantTools(app: AssistantAppStub())
            ) { changes.append($0) }
            let paths = await transport.requests.compactMap { $0.url?.path }
            XCTAssertEqual(paths, ["/v1beta/models/gemini-flash-lite-latest:generateContent"])
            XCTAssertEqual(changes, ["gemini-flash-lite-latest"])
        }
    }

    @MainActor func testWorkingStoredLiteModelStaysSelected() async throws {
        let transport = ScriptedGemini([(Self.answer, 200)])
        let model = "gemini-3.5-flash-lite"
        var changes: [String] = []
        _ = try await GeminiTestClock().client(transport).ask(
            "Find a cafe", key: "test-key", model: model, tools: AssistantTools(app: AssistantAppStub())
        ) { changes.append($0) }
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, ["/v1beta/models/\(model):generateContent"])
        XCTAssertTrue(changes.isEmpty)
    }

    @MainActor func testNotFoundAddsExplicitModelSuggestionToCatalog() async throws {
        let transport = ScriptedGemini([
            (#"{"error":{"code":404,"status":"NOT_FOUND","message":"This model models/gemini-flash-lite-latest is no longer available to new users. Please update your code to use models/gemini-3.5-flash-lite."}}"#, 404),
            (Self.models("gemini-3.8-flash"), 200),
            (Self.answer, 200)
        ])
        var changes: [String] = []
        _ = try await GeminiTestClock().client(transport).ask(
            "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        ) { changes.append($0) }
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, ["/v1beta/models/gemini-flash-lite-latest:generateContent", "/v1beta/models",
                               "/v1beta/models/gemini-3.5-flash-lite:generateContent"])
        XCTAssertEqual(changes, ["gemini-3.5-flash-lite"])
    }

    @MainActor func testUnavailableModelsFollowCatalogOrderWithoutRetryingFailedSuggestions() async throws {
        let transport = ScriptedGemini([
            (#"{"error":{"message":"Model not found. Please use models/gemini-9-flash-preview."}}"#, 404),
            (Self.models("gemini-3.8-flash-lite", "gemini-flash-lite-latest", "gemini-3.8-flash",
                         "gemini-3.7-flash", "gemini-flash-latest", "gemini-2.5-flash"), 200),
            (#"{"error":{"message":"This model is unsupported for generateContent."}}"#, 400),
            (#"{"error":{"message":"Model not found. Please use models/gemini-3.8-flash-lite."}}"#, 404),
            (#"{"error":{"message":"This model is not available."}}"#, 400),
            (Self.answer, 200)
        ])
        var changes: [String] = []
        _ = try await GeminiTestClock().client(transport).ask(
            "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        ) { changes.append($0) }
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, [
            "/v1beta/models/gemini-flash-lite-latest:generateContent", "/v1beta/models",
            "/v1beta/models/gemini-3.8-flash-lite:generateContent", "/v1beta/models/gemini-flash-latest:generateContent",
            "/v1beta/models/gemini-3.8-flash:generateContent", "/v1beta/models/gemini-3.7-flash:generateContent"
        ])
        XCTAssertEqual(changes, ["gemini-3.7-flash"])
    }

    @MainActor func testNotFoundStatusFallsBackEvenWithoutAnErrorMessage() async throws {
        let transport = ScriptedGemini([
            (#"{"error":{"status":"NOT_FOUND"}}"#, 404),
            (Self.models("gemini-3.8-flash"), 200),
            (Self.answer, 200)
        ])
        var changes: [String] = []
        _ = try await GeminiTestClock().client(transport).ask(
            "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        ) { changes.append($0) }
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, [
            "/v1beta/models/gemini-flash-lite-latest:generateContent", "/v1beta/models",
            "/v1beta/models/gemini-3.8-flash:generateContent"
        ])
        XCTAssertEqual(changes, ["gemini-3.8-flash"])
    }

    @MainActor func testUnrelatedBadRequestDoesNotTryAnotherModel() async {
        let transport = ScriptedGemini([(#"{"error":{"message":"Invalid function declaration."}}"#, 400)])
        do {
            _ = try await GeminiTestClock().client(transport).ask(
                "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
            )
            XCTFail("Expected the bad request to be rejected")
        } catch {
            XCTAssertEqual(error as? GeminiError, .rejected)
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    private static func models(_ ids: String...) -> String {
        let entries = ids.map { #"{"name":"models/\#($0)","supportedGenerationMethods":["generateContent"]}"# }
        return #"{"models":[\#(entries.joined(separator: ","))]}"#
    }

    @MainActor func testZeroQuotaRetriesSameQuestionAndPersistsWorkingModel() async throws {
        let transport = ScriptedGemini([
            (#"{"error":{"status":"RESOURCE_EXHAUSTED","message":"Quota exceeded for metric: free_tier_requests, limit: 0","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"17s"}]}}"#, 429),
            (Self.models("gemini-3.8-flash", "gemini-3.5-flash-lite", "gemini-2.5-flash", "gemini-3-flash"), 200),
            (#"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"GenerateRequestsPerDayPerProjectPerModel-FreeTier","quotaValue":"0"}]}]}}"#, 429),
            (Self.answer, 200),
            (Self.answer, 200)
        ])
        let clock = GeminiTestClock()
        let client = clock.client(transport)
        var savedModel = "gemini-3.8-flash"
        var migrateToLite = true
        var modelChanges: [String] = []
        let reply = try await client.ask("Find a cafe", key: "test-key", model: savedModel,
                                         tools: AssistantTools(app: AssistantAppStub()), migrateToLite: migrateToLite) { model in
            savedModel = model
            migrateToLite = false
            modelChanges.append(model)
        }
        XCTAssertEqual(reply, "I found a cafe.")
        XCTAssertEqual(modelChanges, ["gemini-3.8-flash"])
        XCTAssertEqual(clock.waits, [.seconds(1), .seconds(1), .seconds(1)])

        _ = try await client.ask("Find another cafe", key: "test-key", model: savedModel,
                                 tools: AssistantTools(app: AssistantAppStub()), migrateToLite: migrateToLite)
        let requests = await transport.requests
        XCTAssertEqual(requests.compactMap { $0.url?.path }, [
            "/v1beta/models/gemini-flash-lite-latest:generateContent",
            "/v1beta/models",
            "/v1beta/models/gemini-3.5-flash-lite:generateContent",
            "/v1beta/models/gemini-3.8-flash:generateContent",
            "/v1beta/models/gemini-3.8-flash:generateContent"
        ])
        let original = try json(requests[0]) as NSDictionary
        XCTAssertEqual(try json(requests[2]) as NSDictionary, original)
        XCTAssertEqual(try json(requests[3]) as NSDictionary, original)
        XCTAssertEqual(clock.waits.count, 3)
    }

    @MainActor func testPerMinuteQuotaWaitsForRetryInfoAndLogsOnlyQuotaMetadata() async throws {
        let quota = #"{"error":{"message":"private prompt test-key","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"GenerateRequestsPerMinutePerProjectPerModel-FreeTier"},{"quotaId":"test-key"},{"quotaId":"private prompt"}]},{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"17.5s"}]}}"#
        let transport = ScriptedGemini([(quota, 429), (Self.answer, 200)])
        let clock = GeminiTestClock()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let reply = try await ParrotLog.$sink.withValue({ category, _, message in
            if category == .network { events.withLock { $0.append(message) } }
        }) {
            try await clock.client(transport).ask(
                "private prompt", key: "test-key", model: GeminiClient.fallbackModel,
                tools: AssistantTools(app: AssistantAppStub())
            )
        }
        XCTAssertEqual(reply, "I found a cafe.")
        XCTAssertEqual(clock.waits, [.seconds(17.5)])
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.url, requests.last?.url)
        XCTAssertEqual(events.withLock { $0.filter { $0.contains("429") } }, [
            "Gemini 429 (perMinute, quota ID: GenerateRequestsPerMinutePerProjectPerModel-FreeTier, retry delay: 17.5s)"
        ])
    }

    @MainActor func testPerMinuteQuotaWaitsAtMostThreeTimesAcrossToolRounds() async {
        let retry = (#"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"17s"}]}}"#, 429)
        let rateLimit = (#"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"GenerateRequestsPerMinutePerProjectPerModel-FreeTier"}]}]}}"#, 429)
        let transport = ScriptedGemini([retry, (Self.settingsCall, 200), rateLimit, retry, retry])
        let clock = GeminiTestClock()
        do {
            _ = try await clock.client(transport).ask(
                "Read settings", key: "test-key", model: GeminiClient.fallbackModel,
                tools: AssistantTools(app: AssistantAppStub())
            )
            XCTFail("Expected the retry budget to be exhausted")
        } catch {
            XCTAssertEqual(error as? GeminiError, .quota)
        }
        XCTAssertEqual(clock.waits, [.seconds(17), .seconds(1), .seconds(60), .seconds(17)])
        let count = await transport.requests.count
        XCTAssertEqual(count, 5)
    }

    @MainActor func testCancellationDuringQuotaWaitStopsRetry() async {
        let quota = #"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"17s"}]}}"#
        let transport = ScriptedGemini([(quota, 429), (Self.answer, 200)])
        let client = GeminiClient(transport: transport, sleep: { delay in
            withUnsafeCurrentTask { $0?.cancel() }
            try await Task.sleep(for: delay)
        })
        let question = Task {
            try await client.ask("Find a cafe", key: "test-key", model: GeminiClient.fallbackModel,
                                 tools: AssistantTools(app: AssistantAppStub()))
        }
        do {
            _ = try await question.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    @MainActor func testDailyQuotaFallsThroughAllFormsToNextAvailableModel() async throws {
        let metric = #"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaMetric":"generativelanguage.googleapis.com/generate_requests_per_day"}]},{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"17s"}]}}"#
        let id = #"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"GenerateRequestsPerDayPerProjectPerModel-FreeTier"}]}]}}"#
        let message = #"{"error":{"message":"Quota exceeded for metric: generativelanguage.googleapis.com/generate_content_free_tier_requests, limit: 20, model: gemini-3.8-flash ... per day","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"17s"}]}}"#
        let transport = ScriptedGemini([
            (metric, 429),
            (Self.models("gemini-3.8-flash", "gemini-flash-latest", "gemini-3.5-flash-lite"), 200),
            (id, 429), (message, 429), (Self.answer, 200)
        ])
        let clock = GeminiTestClock()
        var changes: [String] = []
        let reply = try await clock.client(transport).ask(
            "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        ) { changes.append($0) }
        XCTAssertEqual(reply, "I found a cafe.")
        XCTAssertEqual(changes, ["gemini-3.8-flash"])
        XCTAssertEqual(clock.waits, Array(repeating: .seconds(1), count: 4))
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, [
            "/v1beta/models/gemini-flash-lite-latest:generateContent", "/v1beta/models",
            "/v1beta/models/gemini-3.5-flash-lite:generateContent", "/v1beta/models/gemini-flash-latest:generateContent",
            "/v1beta/models/gemini-3.8-flash:generateContent"
        ])
    }

    @MainActor func testDailyQuotaShowsResetTimeAfterAllCandidatesAreExhausted() async {
        let quota = (#"{"error":{"message":"Exceeded requests per day"}}"#, 429)
        let zero = (#"{"error":{"message":"Quota exceeded for metric: free_tier_requests, limit: 0"}}"#, 429)
        let transport = ScriptedGemini([quota, (Self.models("gemini-3.8-flash"), 200), zero])
        let clock = GeminiTestClock()
        do {
            _ = try await clock.client(transport).ask(
                "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
            )
            XCTFail("Expected the daily quota to be exhausted")
        } catch {
            XCTAssertEqual(error as? GeminiError, .dailyQuota)
            XCTAssertEqual(error.localizedDescription,
                           "Gemini's free daily limit is used up — it resets at midnight Pacific time.")
        }
        XCTAssertEqual(clock.waits, [.seconds(1), .seconds(1)])
        let count = await transport.requests.count
        XCTAssertEqual(count, 3)
    }

    @MainActor func testThinkingRejectionRetriesWithoutThinkingAcrossToolRounds() async throws {
        for message in ["This model does not support thinking", "Thinking is not supported by this model",
                        "Unknown field thinkingLevel", "Invalid argument"] {
            let error = #"{"error":{"message":"\#(message)"}}"#
            let transport = ScriptedGemini([(error, 400), (Self.settingsCall, 200), (Self.answer, 200)])
            let reply = try await GeminiTestClock().client(transport).ask(
                "Read settings", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
            )
            XCTAssertEqual(reply, "I found a cafe.")
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 3)
            XCTAssertEqual(Set(requests.compactMap(\.url)).count, 1)
            var original = try json(requests[0])
            XCTAssertEqual(original.removeValue(forKey: "generationConfig") as? [String: [String: String]],
                           ["thinkingConfig": ["thinkingLevel": "low"]])
            XCTAssertEqual(try json(requests[1]) as NSDictionary, original as NSDictionary)
            XCTAssertNil(try json(requests[2])["generationConfig"])
        }
    }

    @MainActor func testThinkingRejectionOnLaterToolRoundDoesNotRetry() async {
        let error = (#"{"error":{"message":"Invalid argument"}}"#, 400)
        let transport = ScriptedGemini([(Self.settingsCall, 200), error])
        do {
            _ = try await GeminiTestClock().client(transport).ask(
                "Read settings", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
            )
            XCTFail("Expected the bad request to be rejected")
        } catch {
            XCTAssertEqual(error as? GeminiError, .rejected)
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    @MainActor func testUnavailableModelTakesPriorityOverInvalidArgument() async throws {
        let model = "gemini-3.5-flash-lite"
        let transport = ScriptedGemini([
            (#"{"error":{"message":"Invalid argument: this model is unavailable, even with thinking disabled"}}"#, 400),
            (Self.models(model), 200), (Self.answer, 200)
        ])
        let reply = try await GeminiTestClock().client(transport).ask(
            "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        )
        XCTAssertEqual(reply, "I found a cafe.")
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, ["/v1beta/models/\(GeminiClient.fallbackModel):generateContent",
                               "/v1beta/models", "/v1beta/models/\(model):generateContent"])
    }

    @MainActor func testRepeatedInvalidArgumentAfterDisablingThinkingFallsBack() async throws {
        let model = "gemini-3.5-flash-lite"
        let error = (#"{"error":{"message":"Invalid argument"}}"#, 400)
        let transport = ScriptedGemini([error, error, (Self.models(model), 200), (Self.answer, 200)])
        var changes: [String] = []
        _ = try await GeminiTestClock().client(transport).ask(
            "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        ) { changes.append($0) }
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.httpMethod }, ["POST", "POST", "GET", "POST"])
        XCTAssertNotNil(try json(requests[0])["generationConfig"])
        XCTAssertNil(try json(requests[1])["generationConfig"])
        XCTAssertEqual(changes, [model])
    }

    @MainActor func testEmptyFallbackRepliesOnlyReportTheModelWithAFinalAnswer() async throws {
        let working = "gemini-3.1-flash-lite"
        let transport = ScriptedGemini([
            (#"{"error":{"message":"This model is unavailable"}}"#, 400),
            (Self.models("gemini-3.8-flash-lite", "gemini-3.5-flash-lite", "gemini-3.3-flash-lite", working), 200),
            (Self.settingsCall, 200),
            (#"{"candidates":[{"content":{"parts":[]}}]}"#, 200),
            (#"{"candidates":[{"finishReason":"SAFETY","content":{"parts":[{"text":"hidden","thought":true}]}}]}"#, 200),
            (#"{"candidates":[{"finishReason":"OTHER","content":{"parts":[{"text":" "}]}}]}"#, 200),
            (Self.answer, 200)
        ])
        var changes: [String] = []
        let reply = try await GeminiTestClock().client(transport).ask(
            "Read settings", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        ) { changes.append($0) }
        XCTAssertEqual(reply, "I found a cafe.")
        XCTAssertEqual(changes, [working])
    }

    @MainActor func testToolCallFollowedByMissingPartsNeverReportsAModelChange() async {
        let transport = ScriptedGemini([
            (Self.settingsCall, 200), (#"{"candidates":[{"content":{"role":"model"}}]}"#, 200),
            (Self.models(GeminiClient.fallbackModel), 200)
        ])
        var changes: [String] = []
        do {
            _ = try await GeminiTestClock().client(transport).ask(
                "Read settings", key: "test-key", model: "gemini-retired-pro", tools: AssistantTools(app: AssistantAppStub())
            ) { changes.append($0) }
            XCTFail("Expected unusable reply to fail")
        } catch {
            XCTAssertEqual(error as? GeminiError, .response)
        }
        XCTAssertTrue(changes.isEmpty)
    }

    @MainActor func testTimeoutRetriesEachModelOnceBeforeFallingBack() async throws {
        let transport = ScriptedGemini([
            (Self.models("gemini-3.8-flash", "gemini-3.5-flash-lite"), 200), (Self.answer, 200)
        ], timeouts: [0, 1, 3])
        var changes: [String] = []
        let reply = try await GeminiTestClock().client(transport).ask(
            "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        ) { changes.append($0) }
        XCTAssertEqual(reply, "I found a cafe.")
        XCTAssertEqual(changes, ["gemini-3.5-flash-lite"])
        let requests = await transport.requests
        XCTAssertEqual(requests.compactMap { $0.url?.path }, [
            "/v1beta/models/gemini-flash-lite-latest:generateContent", "/v1beta/models/gemini-flash-lite-latest:generateContent",
            "/v1beta/models", "/v1beta/models/gemini-3.5-flash-lite:generateContent", "/v1beta/models/gemini-3.5-flash-lite:generateContent"
        ])
        XCTAssertTrue(requests.allSatisfy { $0.timeoutInterval == 60 })
    }

    @MainActor func testQuestionDeadlineCancelsAnInFlightRequest() async {
        let transport = SlowGemini()
        let client = GeminiClient(transport: transport, now: { .now.advanced(by: .seconds(-179)) })
        do {
            _ = try await client.ask(
                "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
            )
            XCTFail("Expected the question deadline to cancel the request")
        } catch {
            XCTAssertEqual(error as? GeminiError, .timeout)
        }
        let cancelled = await transport.cancelled
        XCTAssertTrue(cancelled)
    }

    @MainActor func testQuestionDeadlineCapsQuotaWaits() async {
        let quota = (#"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"GenerateRequestsPerMinutePerProjectPerModel-FreeTier"}]},{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"100s"}]}}"#, 429)
        let transport = ScriptedGemini([quota, quota, (Self.answer, 200)])
        let clock = GeminiTestClock()
        do {
            _ = try await clock.client(transport).ask(
                "Find a cafe", key: "test-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
            )
            XCTFail("Expected the question deadline to limit retries")
        } catch {
            XCTAssertEqual(error as? GeminiError, .timeout)
        }
        XCTAssertEqual(clock.waits, [.seconds(100)])
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    @MainActor func testScriptedToolLoopPreservesCallIDsAndThoughtSignatures() async throws {
        let transport = ScriptedGemini([
            (#"{"candidates":[{"content":{"role":"model","parts":[{"thoughtSignature":"a-signature","functionCall":{"id":"call-1","name":"search_places","args":{"query":"cafe"}}},{"thoughtSignature":"another-signature","functionCall":{"id":"call-2","name":"list_settings"}}]}}]}"#, 200),
            (#"{"candidates":[{"content":{"role":"model","parts":[{"text":"hidden thought","thought":true},{"text":"I found a cafe."}]}}]}"#, 200)
        ])
        let app = AssistantAppStub()
        let clock = GeminiTestClock()
        let reply = try await clock.client(transport).ask(
            "Find a cafe", key: "secret-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: app)
        )
        XCTAssertEqual(reply, "I found a cafe.")
        XCTAssertEqual(clock.waits, [.seconds(1)])
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        XCTAssertEqual(first.url?.host, "generativelanguage.googleapis.com")
        XCTAssertEqual(first.url?.path, "/v1beta/models/gemini-flash-lite-latest:generateContent")
        XCTAssertEqual(first.value(forHTTPHeaderField: "x-goog-api-key"), "secret-key")
        XCTAssertFalse(first.url?.absoluteString.contains("secret-key") ?? true)

        let firstBody = try json(first)
        let tools = try XCTUnwrap(firstBody["tools"] as? [[String: Any]])
        let declarations = try XCTUnwrap(tools.first?["functionDeclarations"] as? [[String: Any]])
        XCTAssertTrue(declarations.contains { $0["name"] as? String == "search_places" })
        XCTAssertFalse(declarations.contains { ($0["name"] as? String)?.hasPrefix("start") == true })
        XCTAssertNotNil(firstBody["systemInstruction"])

        let secondBody = try json(try XCTUnwrap(requests.last))
        for body in [firstBody, secondBody] {
            XCTAssertEqual(body["generationConfig"] as? [String: [String: String]],
                           ["thinkingConfig": ["thinkingLevel": "low"]])
        }
        let contents = try XCTUnwrap(secondBody["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.count, 3)
        let modelParts = try XCTUnwrap(contents[1]["parts"] as? [[String: Any]])
        XCTAssertEqual(modelParts.compactMap { $0["thoughtSignature"] as? String },
                       ["a-signature", "another-signature"])
        XCTAssertEqual(modelParts.compactMap { ($0["functionCall"] as? [String: Any])?["id"] as? String },
                       ["call-1", "call-2"])
        let resultParts = try XCTUnwrap(contents[2]["parts"] as? [[String: Any]])
        XCTAssertEqual(resultParts.compactMap { ($0["functionResponse"] as? [String: Any])?["id"] as? String },
                       ["call-1", "call-2"])
        let function = try XCTUnwrap(resultParts.first?["functionResponse"] as? [String: Any])
        XCTAssertEqual(function["id"] as? String, "call-1")
        let result = try XCTUnwrap(function["response"] as? [String: Any])
        let place = try XCTUnwrap((result["places"] as? [[String: Any]])?.first)
        XCTAssertEqual(place["name"] as? String, "Cafe")
        XCTAssertEqual(place["latitude"] as? Double, app.cafe.coordinate.latitude)
        XCTAssertEqual(place["opening_hours"] as? String, app.cafe.openingHours)
    }

    @MainActor func testLoopStopsAfterSixteenToolRounds() async throws {
        let transport = ScriptedGemini(Array(repeating: (Self.settingsCall, 200), count: 17))
        do {
            _ = try await GeminiTestClock().client(transport).ask(
                "Read settings", key: "secret-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
            )
            XCTFail("Expected the tool loop to stop")
        } catch {
            XCTAssertEqual(error as? GeminiError, .toolLimit)
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 17)
        let succeeds = ScriptedGemini(Array(repeating: (Self.settingsCall, 200), count: 16) + [(Self.answer, 200)])
        let reply = try await GeminiTestClock().client(succeeds).ask(
            "Read settings", key: "secret-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
        )
        XCTAssertEqual(reply, "I found a cafe.")
    }

    @MainActor func testRejectsStartAndInventedPlacesAndForgetsIDsAcrossRequests() async throws {
        let app = AssistantAppStub()
        let tools = AssistantTools(app: app)
        let id = try await lookup(tools)
        let start = await tools.call("start_teleport", arguments: ["place_id": id])
        XCTAssertNotNil(start["error"])
        let fabricated = await tools.call("set_up", arguments: [
            "kind": "teleport", "latitude": 40.1, "longitude": 12.1
        ])
        XCTAssertNotNil(fabricated["error"])
        XCTAssertTrue(app.prepared.isEmpty)

        let setup = ["kind": "teleport", "place_id": id]
        let sameRequest = await tools.call("set_up", arguments: setup)
        XCTAssertNil(sameRequest["error"])
        let laterRequest = await AssistantTools(app: app).call("set_up", arguments: setup)
        XCTAssertNotNil(laterRequest["error"])
        XCTAssertEqual(app.prepared, [.teleport(app.cafe)])
    }

    @MainActor func testCoordinatePairsCannotBeTurnedIntoVerifiedPlaceHandles() async {
        let tools = AssistantTools(app: AssistantAppStub())
        let search = await tools.call("search_places", arguments: ["query": "47.6, -122.3"])
        let geocode = await tools.call("geocode", arguments: ["query": "47.6 -122.3"])
        for result in [search, geocode] {
            XCTAssertNotNil(result["error"])
            XCTAssertNil(result["places"])
        }
    }

    @MainActor func testOnlyDeletesSavesCreatedInThisRequest() async throws {
        let app = AssistantAppStub()
        app.saves = [.init(id: "old", kind: .favorite, name: "Cafe", setup: .teleport(app.cafe))]
        let tools = AssistantTools(app: app)
        _ = await tools.call("list_saved", arguments: ["kind": "all"])
        let old = await tools.call("delete_save", arguments: ["id": "old"])
        XCTAssertNotNil(old["error"])
        let overwrite = await tools.call("overwrite_save", arguments: ["id": "old"])
        XCTAssertNotNil(overwrite["error"])

        let id = try await lookup(tools)
        let result = await tools.call("create_save", arguments: [
            "name": "Cafe", "setup": ["kind": "teleport", "place_id": id]
        ])
        let new = try XCTUnwrap((result["created"] as? [String: String])?["id"])
        XCTAssertNotEqual(new, "old")
        let laterRequest = await AssistantTools(app: app).call("delete_save", arguments: ["id": new])
        XCTAssertNotNil(laterRequest["error"])
        let deletion = await tools.call("delete_save", arguments: ["id": new])
        XCTAssertNil(deletion["error"])
        XCTAssertEqual(app.deletions, [new])
        XCTAssertEqual(app.saves.map(\.id), ["old"])
    }

    @MainActor func testSettingsAllowListAndUndoAndPlaybackGuard() async throws {
        let app = AssistantAppStub()
        let tools = AssistantTools(app: app)
        for restricted in ["assistantEnabled", "api_key", "vpn", "pairing"] {
            let result = await tools.call("change_setting", arguments: ["setting": restricted, "value": "true"])
            XCTAssertNotNil(result["error"])
        }
        let change = await tools.call("change_setting", arguments: ["setting": "units", "value": "kmh"])
        XCTAssertNil(change["error"])
        XCTAssertEqual(app.settings[.units], "kmh")
        XCTAssertEqual(tools.changes, [.init(setting: .units, before: "mph", after: "kmh")])

        let id = try await lookup(tools)
        app.canMakeChanges = false
        let blockedChange = await tools.call("change_setting", arguments: ["setting": "signal_bars", "value": "4"])
        XCTAssertNotNil(blockedChange["error"])
        let blockedSetup = await tools.call("set_up", arguments: ["kind": "teleport", "place_id": id])
        XCTAssertNotNil(blockedSetup["error"])
        let blockedSave = await tools.call("create_save", arguments: [
            "name": "Cafe", "setup": ["kind": "teleport", "place_id": id]
        ])
        XCTAssertNotNil(blockedSave["error"])
        XCTAssertTrue(app.prepared.isEmpty)
        XCTAssertTrue(app.saves.isEmpty)
        XCTAssertFalse(AssistantTools.undoSettings(tools.changes, in: app))

        app.canMakeChanges = true
        XCTAssertTrue(AssistantTools.undoSettings(tools.changes, in: app))
        XCTAssertEqual(app.settings, [.units: "mph", .signalBars: "auto", .followRealRoads: "unset"])
    }

    @MainActor func testPlanValidatesEveryStepAndDoesNotPrepareOrStart() async throws {
        let app = AssistantAppStub()
        let tools = AssistantTools(app: app)
        let id = try await lookup(tools)
        let first: [String: Any] = ["kind": "travel", "to": id, "mode": "drive"]
        let invalid: [String: Any] = ["kind": "wander", "center": "fabricated", "minutes": 20]
        let failure = await tools.call("propose_plan", arguments: ["steps": [first, invalid]])
        XCTAssertNotNil(failure["error"])
        XCTAssertTrue(tools.steps.isEmpty)
        let second: [String: Any] = ["kind": "wander", "center": id, "minutes": 20]
        let success = await tools.call("propose_plan", arguments: ["steps": [first, second]])
        XCTAssertNil(success["error"])
        XCTAssertEqual(tools.steps.map(\.minutes), [1, 20])
        XCTAssertEqual(tools.steps.first?.setup, .travel(to: app.cafe, mode: .drive))
        let unconnected = await tools.call("propose_plan", arguments: [
            "steps": [["kind": "stay", "at": id, "minutes": 30]]
        ])
        XCTAssertNotNil(unconnected["error"])
        XCTAssertEqual(tools.steps.map(\.minutes), [1, 20])
        XCTAssertTrue(app.prepared.isEmpty)
    }

    @MainActor func testPlanDurationBoundsAndTotalAreEnforced() async throws {
        let tools = AssistantTools(app: AssistantAppStub())
        let id = try await lookup(tools)
        func step(_ minutes: Any) -> [String: Any] {
            ["kind": "wander", "center": id, "minutes": minutes]
        }

        let valid = await tools.call("propose_plan", arguments: ["steps": [step(720), step(239), step(1)]])
        XCTAssertNil(valid["error"])
        XCTAssertEqual(tools.steps.map(\.minutes), [720, 239, 1])

        for invalid: [[String: Any]] in [
            [step(0), step(1)], [step(721), step(1)], [step(1.5), step(1)],
            [step(true), step(1)], [step(720), step(241)], [step(1), ["kind": "wander", "center": id]]
        ] {
            let rejected = await tools.call("propose_plan", arguments: ["steps": invalid])
            XCTAssertNotNil(rejected["error"])
            XCTAssertEqual(tools.steps.map(\.minutes), [720, 239, 1])
        }
    }

    @MainActor func testUnestimatedTravelUsesModeAndPreviousStopAndCountsTowardThePlanCap() async throws {
        let app = AssistantAppStub()
        let start = Coordinate(latitude: 0, longitude: 0)
        let end = MovementGeodesy.destination(from: start, bearing: 90, distance: 4_990)
        app.location = start
        app.saves = [.init(id: "home", kind: .home, name: "Home",
                           setup: .teleport(.init(name: "Home", coordinate: start)))]
        app.searchResults = { _, _, _ in [AssistantPlace(name: "Cafe", coordinate: end)] }
        let tools = AssistantTools(app: app)
        let cafe = try await lookup(tools)
        let search = await tools.call("search_places", arguments: ["query": "Home"])
        let places = try XCTUnwrap(search["places"] as? [[String: Any]])
        let home = try XCTUnwrap(places.first?["id"] as? String)
        let walk: [String: Any] = ["kind": "travel", "to": cafe, "mode": "walk"]
        let bike: [String: Any] = ["kind": "travel", "to": home, "mode": "bike"]
        let drive: [String: Any] = ["kind": "travel", "to": cafe, "mode": "drive"]
        let plan = await tools.call("propose_plan", arguments: ["steps": [walk, bike, drive]])
        let rows = try XCTUnwrap(plan["steps"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["minutes"] as? Int }, [78, 26, 10])
        XCTAssertEqual(tools.steps.map(\.minutes), [78, 26, 10])

        let stay: [String: Any] = ["kind": "stay", "at": cafe, "minutes": 720]
        var secondStay: [String: Any] = ["kind": "stay", "at": cafe, "minutes": 126]
        let atCap = await tools.call("propose_plan", arguments: ["steps": [walk, bike, drive, stay, secondStay]])
        XCTAssertNil(atCap["error"])
        secondStay["minutes"] = 127
        let rejected = await tools.call("propose_plan", arguments: ["steps": [walk, bike, drive, stay, secondStay]])
        let error = try XCTUnwrap(rejected["error"] as? String)
        XCTAssertTrue(error.hasPrefix("Keep the plan to 16 hours or less."))
        XCTAssertTrue(error.contains("Leg 1: walk 5 km from the current location to Cafe ≈ 1 h 18 min."))
        XCTAssertTrue(error.contains("Leg 2: bike 5 km from Cafe to Home ≈ 26 min."))
        XCTAssertTrue(error.contains("Leg 3: drive 5 km from Home to Cafe ≈ 10 min."))
        XCTAssertEqual(tools.steps.map(\.minutes), [78, 26, 10, 720, 126])
    }

    @MainActor func testLongWalkReturnsLegEstimatesAndDriveThenWalkPasses() async throws {
        let app = AssistantAppStub()
        let start = Coordinate(latitude: 0, longitude: 0)
        let market = MovementGeodesy.destination(from: start, bearing: 90, distance: 59_990)
        let bell = MovementGeodesy.destination(from: market, bearing: 90, distance: 990)
        let trail = MovementGeodesy.destination(from: bell, bearing: 90, distance: 990)
        app.location = start
        app.searchResults = { _, _, _ in [
            AssistantPlace(name: "Reading Terminal Market", coordinate: market),
            AssistantPlace(name: "Liberty Bell", coordinate: bell),
            AssistantPlace(name: "Schuylkill River Trail", coordinate: trail)
        ] }
        let tools = AssistantTools(app: app)
        let search = await tools.call("search_places", arguments: ["query": "Philadelphia stops"])
        let places = try XCTUnwrap(search["places"] as? [[String: Any]])
        let ids = try places.map { try XCTUnwrap($0["id"] as? String) }
        XCTAssertEqual(ids.count, 3)
        let walks: [[String: Any]] = ids.map { ["kind": "travel", "to": $0, "mode": "walk"] }
        let firstWalk = try XCTUnwrap(walks.first)

        let longLeg = await tools.call("propose_plan", arguments: ["steps": [firstWalk]])
        let legError = try XCTUnwrap(longLeg["error"] as? String)
        XCTAssertTrue(legError.hasPrefix("Keep each travel leg to 2 hours or less."))
        XCTAssertTrue(legError.contains("Leg 1: walk 60 km from the current location to Reading Terminal Market ≈ 15 h 36 min."))
        XCTAssertTrue(legError.contains("Use mode \"drive\" for legs longer than about 5 km unless the user asked to walk or bike that far."))

        let overCap = await tools.call("propose_plan", arguments: ["steps": walks])
        let capError = try XCTUnwrap(overCap["error"] as? String)
        XCTAssertTrue(capError.hasPrefix("Keep the plan to 16 hours or less."))
        XCTAssertTrue(capError.contains("Leg 2: walk 1 km from Reading Terminal Market to Liberty Bell ≈ 16 min."))
        XCTAssertTrue(capError.contains("Leg 3: walk 1 km from Liberty Bell to Schuylkill River Trail ≈ 16 min."))
        XCTAssertTrue(tools.steps.isEmpty)

        var revised = walks
        revised[0]["mode"] = "drive"
        let plan = await tools.call("propose_plan", arguments: ["steps": revised])
        XCTAssertNil(plan["error"])
        XCTAssertEqual(tools.steps.map(\.minutes), [117, 16, 16])
        XCTAssertEqual(tools.steps.map { $0.setup.title }, [
            "Drive to Reading Terminal Market", "Walk to Liberty Bell", "Walk to Schuylkill River Trail"
        ])
    }

    @MainActor func testPlaceSearchOffersGlobalAndLocalLandmarksAndBatchesRegionQueries() async throws {
        let app = AssistantAppStub()
        let paris = AssistantPlace(name: "Paris", coordinate: .init(latitude: 48.85, longitude: 2.35))
        let tower = AssistantPlace(name: "Eiffel Tower", coordinate: .init(latitude: 48.8584, longitude: 2.2945),
                                   locality: "Paris", country: "France")
        let localTower = AssistantPlace(name: "Local Eiffel Tower", coordinate: app.cafe.coordinate,
                                        locality: "Seattle", country: "United States")
        let fillers = (1...8).map {
            AssistantPlace(name: "Match \($0)", coordinate: .init(latitude: 48.85, longitude: Double($0)))
        }
        app.searchResults = { query, anchor, geocode in
            if query == "Paris, France", anchor == nil, geocode { return [paris] }
            if anchor == paris.coordinate { return [tower] }
            return anchor == nil ? [tower] + fillers : [localTower]
        }
        let transport = try toolScript([
            [("search_places", ["queries": ["Eiffel Tower", "Cafe"]])],
            [("geocode", ["query": "Eiffel Tower", "near": "Paris, France"])],
            [("search_places", ["queries": ["Eiffel Tower", "Cafe"], "near": "Paris, France"])],
            [("set_up", ["kind": "teleport", "place_id": "@Eiffel Tower@"])]
        ])
        let reply = try await ask("Teleport me to the Eiffel Tower", app: app, transport: transport)
        XCTAssertEqual(app.prepared, [.teleport(tower)])
        XCTAssertTrue(reply.hasSuffix("Press Start when you're ready."))
        XCTAssertEqual(app.searches.map(\.query), [
            "Eiffel Tower", "Eiffel Tower", "Cafe", "Cafe", "Paris, France", "Eiffel Tower",
            "Paris, France", "Eiffel Tower", "Cafe"
        ])
        XCTAssertEqual(app.searches.map(\.near), [
            nil, app.location, nil, app.location, nil, paris.coordinate, nil, paris.coordinate, paris.coordinate
        ])
        XCTAssertEqual(app.searches.map(\.geocode), [false, false, false, false, true, true, true, false, false])
        let requests = await transport.requests
        let results = try XCTUnwrap(Self.toolResults(in: requests[1]).first?["results"] as? [[String: Any]])
        let candidates = try XCTUnwrap(results.first?["places"] as? [[String: Any]])
        XCTAssertEqual(candidates.count, 5)
        XCTAssertEqual(candidates.first?["locality"] as? String, "Paris")
        XCTAssertEqual(candidates.first?["country"] as? String, "France")
        XCTAssertGreaterThan(candidates.first?["distance_meters"] as? Double ?? 0, 1_000_000)
        XCTAssertTrue(candidates.contains { $0["name"] as? String == "Local Eiffel Tower" })
    }

    @MainActor func testTimedWanderUsesVerifiedStartAndTheSingleStepPlayer() async throws {
        let app = AssistantAppStub()
        let start = AssistantPlace(name: "Start Cafe", coordinate: .init(latitude: 47.612, longitude: -122.324))
        app.saves = [.init(id: "favorite", kind: .favorite, name: start.name, setup: .teleport(start))]
        let transport = try toolScript([
            [("search_places", ["query": "Town center"]), ("list_saved", ["kind": "favorite"])],
            [("get_saved", ["id": "favorite"])],
            [("set_up", ["kind": "wander", "center": "@Cafe@", "start_place": "@Start Cafe@",
                         "duration_minutes": 180, "radius_meters": 500])]
        ])
        let tools = AssistantTools(app: app)
        _ = try await ask("Wander for 3 hours starting at Start Cafe", app: app, transport: transport, tools: tools)
        let step = try XCTUnwrap(tools.steps.first)
        XCTAssertEqual(tools.steps.count, 1)
        XCTAssertEqual(step.minutes, 180)
        guard case let .wander(area) = step.setup else { return XCTFail("Expected Wander") }
        XCTAssertEqual(area.center, app.cafe.coordinate)
        XCTAssertEqual(area.startPoint, start.coordinate)
        XCTAssertTrue(app.prepared.isEmpty)
        let badDuration = await tools.call("set_up", arguments: ["saved_id": "favorite", "duration_minutes": 20])
        XCTAssertNotNil(badDuration["error"])
        XCTAssertEqual(tools.steps, [step])

        let dogWalk = try toolScript([
            [("current_place", [:])],
            [("set_up", ["kind": "wander", "center": "@Current location@", "duration_minutes": 20, "radius_meters": 300])]
        ])
        let dogTools = AssistantTools(app: app)
        _ = try await ask("Walk my dog around the block for 20 minutes", app: app, transport: dogWalk, tools: dogTools)
        XCTAssertEqual(dogTools.steps, [.init(setup: .wander(.init(center: try XCTUnwrap(app.location), radiusMeters: 300)),
                                           minutes: 20)])
    }

    @MainActor func testSequentialPlansUseTravelStayWanderAndExplicitTeleport() async throws {
        let app = AssistantAppStub()
        let home = AssistantPlace(name: "Home", coordinate: try XCTUnwrap(app.location))
        app.saves = [.init(id: "home", kind: .home, name: "My place", setup: .teleport(home))]
        let wander = WanderArea(center: app.cafe.coordinate, radiusMeters: 500, startPoint: app.cafe.coordinate)
        let cases: [(String, [[String: Any]], [AssistantStep])] = [
            ("Drive to town, wander three hours, then drive home", [
                ["kind": "travel", "to": "@Cafe@", "mode": "drive"],
                ["kind": "wander", "center": "@Cafe@", "start_place": "@Cafe@", "duration_minutes": 180],
                ["kind": "travel", "to": "@Home@", "mode": "drive"]
            ], [.init(setup: .travel(to: app.cafe, mode: .drive), minutes: 1),
                .init(setup: .wander(wander), minutes: 180),
                .init(setup: .travel(to: home, mode: .drive), minutes: 1)]),
            ("Work at the café 9 to 5", [
                ["kind": "travel", "to": "@Cafe@", "mode": "walk"],
                ["kind": "stay", "at": "@Cafe@", "minutes": 480]
            ], [.init(setup: .travel(to: app.cafe, mode: .walk), minutes: 7),
                .init(setup: .stay(at: app.cafe), minutes: 480)]),
            ("Teleport to the café then walk home", [
                ["kind": "teleport", "to": "@Cafe@"],
                ["kind": "travel", "to": "@Home@", "mode": "walk"]
            ], [.init(setup: .teleport(app.cafe), minutes: 0),
                .init(setup: .travel(to: home, mode: .walk), minutes: 7)])
        ]
        for (prompt, steps, expected) in cases {
            let tools = AssistantTools(app: app)
            let transport = try toolScript([
                [("search_places", ["queries": ["Cafe", "Home"]])],
                [("propose_plan", ["steps": steps])]
            ])
            let reply = try await ask(prompt, app: app, transport: transport, tools: tools)
            XCTAssertEqual(tools.steps, expected)
            XCTAssertTrue(reply.hasSuffix("Press Start when you're ready."))
        }
        XCTAssertFalse(app.searches.contains { $0.query == "Home" })
        XCTAssertTrue(app.prepared.isEmpty)
    }

    @MainActor func testSingleTravelPreparesARouteFromCurrentLocation() async throws {
        let app = AssistantAppStub()
        let origin = AssistantPlace(name: "Current location", coordinate: try XCTUnwrap(app.location),
                                    isCurrentLocation: true)
        for (prompt, mode) in [("Start walking to the train station now", TravelMode.walk),
                               ("Go to the nearest pharmacy by bike", .bike), ("Drive to the cafe", .drive)] {
            let transport = try toolScript([
                [("search_places", ["query": "destination"])],
                [("set_up", ["kind": "route", "to": "@Cafe@", "mode": mode.rawValue])]
            ], reply: "Your route is ready. Tap Start to begin.")
            let tools = AssistantTools(app: app)
            let reply = try await ask(prompt, app: app, transport: transport, tools: tools)
            XCTAssertEqual(reply, "Your route is ready. Press Start when you're ready.")
            XCTAssertEqual(app.prepared.last, .route(stops: [origin, app.cafe], mode: mode, speedPercent: nil))
            XCTAssertTrue(tools.steps.isEmpty)
        }
    }

    @MainActor func testRealRoadsAndNewFavoriteCanBeChangedInOneToolRoundWithUndo() async throws {
        let app = AssistantAppStub()
        let transport = try toolScript([
            [("search_places", ["query": "Cafe"]), ("list_settings", [:])],
            [("change_setting", ["setting": "follow_real_roads", "value": "true"]),
             ("create_save", ["name": "Cafe", "setup": ["kind": "teleport", "place_id": "@Cafe@"]])]
        ], reply: "Real roads are on and Cafe is saved.")
        let tools = AssistantTools(app: app)
        let reply = try await ask("Turn on real roads and save Cafe as a favorite", app: app, transport: transport, tools: tools)
        XCTAssertEqual(reply, "Real roads are on and Cafe is saved.")
        XCTAssertEqual(app.setting(.followRealRoads), "true")
        XCTAssertEqual(app.saves.map(\.name), ["Cafe"])
        XCTAssertTrue(app.prepared.isEmpty)
        XCTAssertEqual(tools.changes, [.init(setting: .followRealRoads, before: "unset", after: "true")])
        XCTAssertTrue(AssistantTools.undoSettings(tools.changes, in: app))
        XCTAssertEqual(app.setting(.followRealRoads), "unset")
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        let results = try Self.toolResults(in: requests[2])
        XCTAssertEqual(results.count, 4)
        XCTAssertEqual(results.dropFirst(2).first?["setting"] as? String, "follow_real_roads")
        XCTAssertNotNil(results.last?["created"])
    }

    @MainActor func testAmbiguousRequestAsksOneQuestionWithoutChanges() async throws {
        let app = AssistantAppStub()
        app.saves = [.init(id: "favorite", kind: .favorite, name: "Cafe", setup: .teleport(app.cafe))]
        let transport = try toolScript([], reply: "What would you like to set up?")
        let tools = AssistantTools(app: app)
        let reply = try await ask("Do something", app: app, transport: transport, tools: tools)
        XCTAssertEqual(reply, "What would you like to set up?")
        XCTAssertTrue(app.prepared.isEmpty && app.searches.isEmpty && tools.steps.isEmpty && tools.changes.isEmpty)
        XCTAssertEqual(app.saves.map(\.id), ["favorite"])
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        let body = try json(try XCTUnwrap(requests.first))
        let instruction = try XCTUnwrap(body["systemInstruction"] as? [String: [[String: String]]])
        let systemPrompt = try XCTUnwrap(instruction["parts"]?.first?["text"])
        for rule in ["ask one short clarifying question and make no changes", "Never pick an unrequested saved item",
                     "one or two short sentences", "only if explicitly requested", "Never start playback"] {
            XCTAssertTrue(systemPrompt.contains(rule), "Missing prompt rule: \(rule)")
        }
    }

    @MainActor private func ask(_ prompt: String, app: AssistantAppStub, transport: ScriptedGemini,
                                tools: AssistantTools? = nil) async throws -> String {
        try await GeminiTestClock().client(transport).ask(
            prompt, key: "secret-key", model: GeminiClient.fallbackModel, tools: tools ?? AssistantTools(app: app)
        )
    }

    private func toolScript(_ rounds: [[(String, [String: Any])]], reply: String = "Ready.") throws -> ScriptedGemini {
        let turns = rounds.map { round in
            round.map { name, args in ["functionCall": ["name": name, "args": args]] as [String: Any] }
        } + [[["text": reply]]]
        let replies = try turns.map { parts in
            let data = try JSONSerialization.data(withJSONObject: ["candidates": [["content": ["role": "model", "parts": parts]]]])
            return (String(decoding: data, as: UTF8.self), 200)
        }
        return ScriptedGemini(replies) { body, request in
            var resolved = body
            for result in try Self.toolResults(in: request) {
                let groups = result["results"] as? [[String: Any]] ?? [result]
                for group in groups {
                    for place in group["places"] as? [[String: Any]] ?? [] {
                        guard let name = place["name"] as? String, let id = place["id"] as? String else { continue }
                        resolved = resolved.replacingOccurrences(of: "@\(name)@", with: id)
                    }
                }
            }
            return resolved
        }
    }

    private static func toolResults(in request: URLRequest) throws -> [[String: Any]] {
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
        return contents.flatMap { content in
            (content["parts"] as? [[String: Any]] ?? []).compactMap { part in
                (part["functionResponse"] as? [String: Any])?["response"] as? [String: Any]
            }
        }
    }

    @MainActor func testKeyCannotBeSentInPromptOrModelToolArguments() async throws {
        let key = "secret-key"
        let app = AssistantAppStub()
        let transport = ScriptedGemini([
            (#"{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"create_save","args":{"name":"secret-key"}}}]}}]}"#, 200)
        ])
        let client = GeminiClient(transport: transport)
        let tools = AssistantTools(app: app)
        for (prompt, expected) in [("Here is secret-key", GeminiError.keyInMessage), ("Save a place", .response)] {
            do {
                _ = try await client.ask(prompt, key: key, model: GeminiClient.fallbackModel, tools: tools)
                XCTFail("Expected the request to be rejected")
            } catch {
                XCTAssertEqual(error as? GeminiError, expected)
            }
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(String(decoding: try XCTUnwrap(requests.first?.httpBody), as: UTF8.self).contains(key))
        XCTAssertTrue(app.saves.isEmpty)
    }

    @MainActor func testModelIdentifierCannotPutTheKeyInTheURL() async throws {
        let key = "gemini-3.8-flash"
        let models = #"{"models":[{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["generateContent"]}]}"#
        let transport = ScriptedGemini([(models, 200)])
        let client = GeminiClient(transport: transport)
        do {
            _ = try await client.validateKey(key)
            XCTFail("Expected validation to reject the model identifier")
        } catch {
            XCTAssertEqual(error as? GeminiError, .key)
        }
        do {
            _ = try await client.ask("Find a cafe", key: key, model: key, tools: AssistantTools(app: AssistantAppStub()))
            XCTFail("Expected the request to be rejected before sending")
        } catch {
            XCTAssertEqual(error as? GeminiError, .key)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(requests.first?.url?.absoluteString.contains(key) ?? true)
    }

    @MainActor func testQuotaAndOfflineErrorsStayFriendly() async {
        for (transport, expected) in [(ScriptedGemini([("{}", 429)]), GeminiError.quota),
                                      (OfflineGemini(), GeminiError.network)] as [(any GeminiTransport, GeminiError)] {
            do {
                _ = try await GeminiClient(transport: transport).validateKey("test-key")
                XCTFail("Expected validation to fail")
            } catch {
                XCTAssertEqual(error as? GeminiError, expected)
            }
        }
    }

    @MainActor func testRequestLogsContainNoKeyPromptCoordinatesOrRawError() async throws {
        let key = "secret-key"
        let prompt = "private prompt"
        let transport = ScriptedGemini([
            (#"{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"geocode","args":{"query":"cafe"}}}]}}]}"#, 200),
            (#"{"error":{"message":"secret-key private prompt 47.612345 -122.324567","details":[{"reason":"API_KEY_INVALID"}]}}"#, 400)
        ])
        let events = OSAllocatedUnfairLock(initialState: [String]())
        try await ParrotLog.$sink.withValue({ category, _, message in
            if category == .network { events.withLock { $0.append(message) } }
        }) {
            do {
                _ = try await GeminiTestClock().client(transport).ask(
                    prompt, key: key, model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
                )
                XCTFail("Expected Gemini to reject the key")
            } catch let error as GeminiError {
                XCTAssertEqual(error, .key)
            }
        }
        XCTAssertEqual(events.withLock { $0 }, [
            "Gemini request started", "Gemini request ended", "Gemini request started",
            "Gemini request failed (key)", "Gemini request ended"
        ])
    }

    private func json(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor private func lookup(_ tools: AssistantTools) async throws -> String {
        let result = await tools.call("search_places", arguments: ["query": "cafe"])
        return try XCTUnwrap((result["places"] as? [[String: Any]])?.first?["id"] as? String)
    }
}


private actor SlowGemini: GeminiTransport {
    private(set) var cancelled = false

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            try await Task.sleep(for: .seconds(5))
            throw URLError(.badServerResponse)
        } catch is CancellationError {
            cancelled = true
            throw CancellationError()
        }
    }
}

private struct OfflineGemini: GeminiTransport {
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        throw URLError(.notConnectedToInternet)
    }
}
