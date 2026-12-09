import ParrotCore
import SwiftUI
import UniformTypeIdentifiers

struct SetupPairingActions: View {
    let store: PairingStore
    @State private var showImporter = false
    @State private var confirmForget = false

    var body: some View {
        Group {
            if let identity = store.identity {
                LabeledContent(identity.label, value: identity.value)
                    .font(.subheadline)
                Button("Forget pairing file", role: .destructive) { confirmForget = true }
                    .buttonStyle(.borderless)
                    .confirmationDialog("Forget this pairing file?", isPresented: $confirmForget, titleVisibility: .visible) {
                        Button("Forget pairing file", role: .destructive) {
                            do { try store.forget() }
                            catch {
                                ParrotLog.failure(.ui, "SetupPairingActions", error)
                                store.errorMessage = error.localizedDescription
                            }
                        }
                    }
            }
            Button(store.identity == nil ? "Import pairing file…" : "Replace pairing file…") {
                showImporter = true
            }
            .buttonStyle(.borderless)
            .fontWeight(.semibold)
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [
                .propertyList,
                UTType(importedAs: "app.parrot.mobiledevicepairing", conformingTo: .data),
                UTType(importedAs: "app.parrot.rppairing", conformingTo: .data),
            ]) { result in
                switch result {
                case .success(let url):
                    store.importFile(at: url)
                case .failure(let error):
                    let cocoaError = error as NSError
                    if cocoaError.domain != NSCocoaErrorDomain || cocoaError.code != NSUserCancelledError {
                        store.errorMessage = PairingStoreError.unreadable.localizedDescription
                    }
                }
            }
            if let error = store.errorMessage {
                Text(error).font(.footnote).foregroundStyle(ParrotPalette.danger)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
    }
}
