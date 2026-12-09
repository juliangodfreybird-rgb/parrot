import ParrotCore
import SwiftUI

struct GeminiSetupSheet: View {
    @Binding var isPresented: Bool
    let onSave: () -> Void
    @State private var key = ""
    @State private var error: String?
    @State private var saving: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("On Gemini's free tier, Google may use what you type to improve its products. Don't type anything private.")
                }
                Section("Get an API key") {
                    Link("1. Open aistudio.google.com/apikey", destination: URL(string: "https://aistudio.google.com/apikey")!)
                    Text("2. Sign in with a Google account.")
                    Text("3. Choose “Create API key”.")
                    Text("4. Copy the key.")
                    Text("5. Paste it below.")
                }
                Section {
                    SecureField("Gemini API key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(saving != nil)
                    if saving != nil { ProgressView("Checking key…") }
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("AI assistance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        saving?.cancel()
                        isPresented = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(saving != nil || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .task { key = (try? GeminiCredential.load())?.key ?? "" }
            .onDisappear {
                saving?.cancel()
                key = ""
            }
        }
    }

    private func save() {
        let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines)
        error = nil
        saving = Task {
            defer { saving = nil }
            do {
                let model = try await GeminiClient().validateKey(candidate)
                try Task.checkCancellation()
                guard isPresented else { return }
                try GeminiCredential(key: candidate, model: model).save()
                onSave()
                isPresented = false
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
