import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
@Suite struct GeminiConversationTests {
    @Test func newerQuestionCancelsOldToolsAndKeepsUndo() async throws {
        let app = ConversationApp()
        let transport = ConversationTransport()
        let conversation = GeminiConversation(loadCredential: {
            GeminiCredential(key: "test-key", model: GeminiClient.fallbackModel)
        }, client: GeminiClient(transport: transport))

        conversation.input = "Change units"
        conversation.submit(app: app)
        await transport.oldResponse.waitForEntry()
        #expect(conversation.isThinking)
        #expect(conversation.changes.count == 1)
        #expect(app.units == "kmh")

        conversation.input = "A new question"
        conversation.submit(app: app)
        #expect(await waitUntil { conversation.reply == "New answer." })
        transport.oldResponse.resume()
        #expect(await waitUntil { transport.oldRequestWasCancelled })
        #expect(conversation.reply == "New answer.")
        #expect(app.settingsWrites == ["kmh"])

        conversation.dismissResult()
        conversation.reset()
        #expect(conversation.changes.count == 1)
        conversation.undo(app: app)
        #expect(app.settingsWrites == ["kmh", "mph"])
        #expect(conversation.changes.isEmpty)
    }
}

@MainActor
private final class ConversationApp: AssistantApp {
    var settingsWrites: [String] = []
    var units = "mph"
    let canMakeChanges = true

    func findPlaces(_ query: String, near: Coordinate?, geocode: Bool) async throws -> [AssistantPlace] { [] }
    func houseOutline(at coordinate: Coordinate) async -> [Coordinate] { [] }
    func prepare(_ setup: AssistantSetup) throws {}
    func setting(_ setting: AssistantSetting) -> String { units }
    func set(_ setting: AssistantSetting, value: String) {
        settingsWrites.append(value)
        units = value
    }
    func savedItems() -> [AssistantSavedItem] { [] }
    func createSave(name: String, setup: AssistantSetup) throws -> AssistantSavedItem {
        throw AssistantToolError("Unexpected save")
    }
    func deleteSave(_ item: AssistantSavedItem) throws { throw AssistantToolError("Unexpected deletion") }
}

@MainActor
private final class ConversationTransport: GeminiTransport {
    let oldResponse = Suspension()
    private(set) var oldRequestWasCancelled = false
    private var requests = 0

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        requests += 1
        let response: String
        switch requests {
        case 1:
            response = Self.changeUnits("kmh")
        case 2:
            await oldResponse.pause()
            oldRequestWasCancelled = Task.isCancelled
            response = Self.changeUnits("mph")
        default:
            response = #"{"candidates":[{"content":{"parts":[{"text":"New answer."}]}}]}"#
        }
        return (Data(response.utf8), 200)
    }

    private static func changeUnits(_ units: String) -> String {
        #"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"change_setting","args":{"setting":"units","value":"\#(units)"}}}]}}]}"#
    }
}
