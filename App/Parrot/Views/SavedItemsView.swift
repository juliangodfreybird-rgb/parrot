import SwiftUI
import ParrotCore

/// "Save…" button plus a compact "Saved (n)" list for one kind of setup.
struct SavedItemsView: View {
    enum Kind {
        case route, wander, house

        var noun: String {
            switch self {
            case .route: "route"
            case .wander: "Wander area"
            case .house: "house"
            }
        }

        func matches(_ item: SavedItem) -> Bool {
            switch (self, item.content) {
            case (.route, .route), (.wander, .wander), (.house, .house): true
            default: false
            }
        }
    }

    let library: LibraryModel
    let kind: Kind
    let canEdit: Bool
    /// What "Save…" would store right now, or nil if there is nothing to save yet.
    let current: SavedItem.Content?
    let defaultName: String
    let onLoad: (SavedItem) -> Void

    @State private var namingNew = false
    @State private var newName = ""
    @State private var renaming: SavedItem?
    @State private var renameText = ""
    @State private var expanded = false

    private var canLoad: Bool { canEdit && library.canLoad() }

    private var items: [SavedItem] { library.items.filter(kind.matches) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                newName = defaultName
                namingNew = true
            } label: {
                Label("Save…", systemImage: "square.and.arrow.down")
            }
            .disabled(current == nil)
            .help("Save this \(kind.noun) so you can load it later.")

            if let message = library.loadMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if let error = library.lastError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }

            if !items.isEmpty {
                DisclosureGroup("Saved (\(items.count))", isExpanded: $expanded) {
                    VStack(spacing: 4) {
                        ForEach(items) { item in row(item) }
                    }
                    .padding(.top, 4)
                }
            }
        }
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

    private func row(_ item: SavedItem) -> some View {
        Button {
            onLoad(item)
        } label: {
            HStack(spacing: 6) {
                Text(item.name).lineLimit(1)
                Spacer(minLength: 4)
                Text(item.createdAt, format: .dateTime.month(.abbreviated).day())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
            .contentShape(Rectangle())
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(!canLoad)
        .help(canLoad ? "Load “\(item.name)”" : "Stop first to load a saved \(kind.noun).")
        .contextMenu {
            Button("Rename…") {
                renameText = item.name
                renaming = item
            }
            Button("Delete", role: .destructive) { library.delete(item.id) }
        }
    }
}
