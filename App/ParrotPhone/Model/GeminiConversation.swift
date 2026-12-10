import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class GeminiConversation {
    var input = ""
    private(set) var reply: String?
    private(set) var isThinking = false
    @ObservationIgnored private var request: Task<Void, Never>?
    var startIssue: String?
    // Publish the result only when the tool loop finishes.
    private(set) var steps: [AssistantStep] = []
    private(set) var changes: [AssistantSettingChange] = []

    @ObservationIgnored private let loadCredential: () throws -> GeminiCredential?
    @ObservationIgnored private let client: GeminiClient

    init(loadCredential: @escaping () throws -> GeminiCredential? = GeminiCredential.load,
         client: GeminiClient = GeminiClient()) {
        self.loadCredential = loadCredential
        self.client = client
    }

    var changeSummary: String {
        AssistantSetting.allCases.compactMap { setting in
            let edits = changes.filter { $0.setting == setting }
            guard let first = edits.first, let last = edits.last else { return nil }
            return "\(setting.label) \(first.before) → \(last.after)"
        }.joined(separator: ", ")
    }

    func submit(app: any AssistantApp) {
        let prompt = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        cancelRequest()
        dismissResult()
        input = ""
        let credential: GeminiCredential
        do {
            guard let saved = try loadCredential() else {
                reply = "Add a Gemini key in Settings to continue."
                return
            }
            credential = saved
        } catch {
            reply = error.localizedDescription
            return
        }
        let tools = AssistantTools(app: app) { [weak self] change in
            self?.changes.append(change)
        }
        isThinking = true
        request = Task { [weak self, client] in
            var savedModel = credential.model
            do {
                let response = try await client.ask(
                    prompt, key: credential.key, model: credential.model, tools: tools,
                    migrateToLite: credential.hasMigratedToLite != true
                ) { model in
                    guard !Task.isCancelled, let self else { return }
                    do {
                        guard let current = try self.loadCredential(),
                              current.key == credential.key, current.model == savedModel else { return }
                        try GeminiCredential(key: current.key, model: model).save()
                        savedModel = model
                    } catch {
                        ParrotLog.write(.network, "Couldn’t save the Gemini model", level: .error)
                    }
                }
                guard !Task.isCancelled, let self else { return }
                self.steps = tools.steps
                finish(response)
            } catch {
                guard !Task.isCancelled, let self else { return }
                finish(error.localizedDescription)
            }
        }
    }

    private func finish(_ response: String) {
        request = nil
        isThinking = false
        reply = response
    }

    func undo(app: any AssistantApp) {
        if AssistantTools.undoSettings(changes, in: app) { changes = [] }
    }

    func dismissResult() {
        reply = nil
        steps = []
        startIssue = nil
    }

    private func cancelRequest() {
        request?.cancel()
        request = nil
        isThinking = false
    }

    func reset() {
        cancelRequest()
        input = ""
        dismissResult()
    }
}
