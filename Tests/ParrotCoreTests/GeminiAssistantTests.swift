import Foundation
import os
import XCTest
@testable import ParrotCore

private actor ScriptedGemini: GeminiTransport {
    private let replies: [(String, Int)]
    private let timeouts: Set<Int>
    private var nextReply = 0
    private(set) var requests: [URLRequest] = []

    init(_ replies: [(String, Int)], timeouts: Set<Int> = []) {
        self.replies = replies
        self.timeouts = timeouts
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let index = requests.count
        requests.append(request)
        if timeouts.contains(index) { throw URLError(.timedOut) }
        guard replies.indices.contains(nextReply) else { throw URLError(.badServerResponse) }
        let (body, status) = replies[nextReply]
        nextReply += 1
        return (Data(body.utf8), status)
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
    var settings: [AssistantSetting: String] = [.units: "mph", .signalBars: "auto"]

    func findPlaces(_ query: String, near: Coordinate?, geocode: Bool) async throws -> [AssistantPlace] { [cafe] }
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
        for message in ["This model does not support thinking", "Unknown field thinkingLevel", "Invalid argument"] {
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

    @MainActor func testThinkingRejectionRetriesOnlyOnceAndOnlyOnFirstRequest() async {
        let error = (#"{"error":{"message":"Invalid argument"}}"#, 400)
        for first in [error, (Self.settingsCall, 200)] {
            let transport = ScriptedGemini([first, error, (Self.answer, 200)])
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

    @MainActor func testLoopStopsAfterEightToolRounds() async throws {
        let transport = ScriptedGemini(Array(repeating: (Self.settingsCall, 200), count: 9))
        do {
            _ = try await GeminiTestClock().client(transport).ask(
                "Read settings", key: "secret-key", model: GeminiClient.fallbackModel, tools: AssistantTools(app: AssistantAppStub())
            )
            XCTFail("Expected the tool loop to stop")
        } catch {
            XCTAssertEqual(error as? GeminiError, .toolLimit)
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 9)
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
        for restricted in ["assistantEnabled", "api_key", "vpn", "pairing", "followRealRoads"] {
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
        XCTAssertEqual(app.settings, [.units: "mph", .signalBars: "auto"])
    }

    @MainActor func testPlanValidatesEveryStepAndDoesNotPrepareOrStart() async throws {
        let app = AssistantAppStub()
        let tools = AssistantTools(app: app)
        let id = try await lookup(tools)
        let first: [String: Any] = ["kind": "teleport", "place_id": id, "minutes": 5]
        let invalid: [String: Any] = ["kind": "wander", "place_id": "fabricated", "minutes": 20]
        let failure = await tools.call("propose_plan", arguments: ["steps": [first, invalid]])
        XCTAssertNotNil(failure["error"])
        XCTAssertTrue(tools.steps.isEmpty)
        let second: [String: Any] = ["kind": "wander", "place_id": id, "minutes": 20]
        let success = await tools.call("propose_plan", arguments: ["steps": [first, second]])
        XCTAssertNil(success["error"])
        XCTAssertEqual(tools.steps.map(\.minutes), [5, 20])
        XCTAssertTrue(app.prepared.isEmpty)
    }

    @MainActor func testPlanDurationBoundsAndTotalAreEnforced() async throws {
        let tools = AssistantTools(app: AssistantAppStub())
        let id = try await lookup(tools)
        func step(_ minutes: Any) -> [String: Any] {
            ["kind": "teleport", "place_id": id, "minutes": minutes]
        }

        let valid = await tools.call("propose_plan", arguments: ["steps": [step(720), step(239), step(1)]])
        XCTAssertNil(valid["error"])
        XCTAssertEqual(tools.steps.map(\.minutes), [720, 239, 1])

        for invalid: [[String: Any]] in [
            [step(0), step(1)], [step(721), step(1)], [step(1.5), step(1)],
            [step(true), step(1)], [step(720), step(241)], [step(1), ["kind": "teleport", "place_id": id]]
        ] {
            let rejected = await tools.call("propose_plan", arguments: ["steps": invalid])
            XCTAssertNotNil(rejected["error"])
            XCTAssertEqual(tools.steps.map(\.minutes), [720, 239, 1])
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
