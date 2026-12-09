import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class GeminiConversation {
    var input = ""
    private(set) var reply: String?
    private(set) var isThinking = false
    @ObservationIgnored private var request: Task<Void, Never>?
    var isStarting = false
    var startedFirstStep = false
    var startIssue: String?
    // Publish the result only when the tool loop finishes.
    private(set) var steps: [AssistantStep] = []
    private(set) var changes: [AssistantSettingChange] = []

    var changeSummary: String {
        AssistantSetting.allCases.compactMap { setting in
            let edits = changes.filter { $0.setting == setting }
            guard let first = edits.first, let last = edits.last else { return nil }
            return "\(setting.label) \(first.before) → \(last.after)"
        }.joined(separator: ", ")
    }

    func submit(app: any AssistantApp) {
        let prompt = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isThinking, !isStarting else { return }
        dismissResult()
        input = ""
        let credential: GeminiCredential
        do {
            guard let saved = try GeminiCredential.load() else {
                reply = "Add a Gemini key in Settings to continue."
                return
            }
            credential = saved
        } catch {
            reply = error.localizedDescription
            return
        }
        guard !prompt.contains(credential.key) else {
            reply = "Remove the API key from your message and try again."
            return
        }
        let tools = AssistantTools(app: app)
        isThinking = true
        request = Task { [weak self] in
            let response: String
            do {
                response = try await GeminiClient().ask(prompt, key: credential.key, model: credential.model, tools: tools)
            } catch {
                guard !Task.isCancelled else { return }
                response = error.localizedDescription
            }
            guard !Task.isCancelled, let self else { return }
            self.request = nil
            self.isThinking = false
            self.reply = response
            self.steps = tools.steps
            self.changes = tools.changes
        }
    }

    func undo(app: any AssistantApp) {
        if AssistantTools.undoSettings(changes, in: app) { changes = [] }
    }

    func dismissResult() {
        reply = nil
        steps = []
        changes = []
        startIssue = nil
        startedFirstStep = false
    }

    func reset() {
        request?.cancel()
        request = nil
        isThinking = false
        input = ""
        dismissResult()
    }
}
