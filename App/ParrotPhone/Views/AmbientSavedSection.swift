import ParrotCore
import SwiftUI

/// Save… plus the saved list for Wander areas or houses.
struct AmbientSavedSection: View {
    let library: LibraryModel
    let kind: SavedItemsKind
    let items: [SavedItem]
    let current: SavedItem.Content?
    let defaultName: String
    let locked: Bool
    let onLoad: (SavedItem) -> Void

    @State private var namingNew = false
    @State private var newName = ""
    @State private var renaming: SavedItem?
    @State private var renameText = ""

    var body: some View {
        Section {
            Button {
                newName = defaultName
                namingNew = true
            } label: {
                Label("Save…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(current == nil)

            if let message = library.loadMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if let error = library.lastError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                Button { onLoad(item) } label: {
                    HStack {
                        Text(item.name).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(item.createdAt, format: .dateTime.month(.abbreviated).day())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(locked)
                .swipeActions(edge: .trailing) {
                    Button("Delete", systemImage: "trash", role: .destructive) { library.delete(item.id) }
                    Button("Rename", systemImage: "pencil") { startRename(item) }.tint(Color.accentColor)
                }
                .accessibilityAction(named: "Rename") { startRename(item) }
                .accessibilityAction(named: "Delete") { library.delete(item.id) }
            }
        } header: {
            Label(items.isEmpty ? "Saved" : "Saved (\(items.count))", systemImage: "tray.full")
        } footer: {
            if locked && !items.isEmpty { Text("Stop first to load a saved \(kind.noun).") }
        }
        .listRowBackground(Color.phoneSheetCard)
        .alert("Save \(kind.noun)", isPresented: $namingNew) {
            TextField("Name", text: $newName)
            Button("Save") {
                if let current { library.add(name: newName, content: current) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let renaming { library.rename(renaming.id, to: renameText) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private func startRename(_ item: SavedItem) {
        renameText = item.name
        renaming = item
    }
}

enum SavedItemsKind {
    case wander, house
    var noun: String { self == .wander ? "Wander area" : "house" }
}
