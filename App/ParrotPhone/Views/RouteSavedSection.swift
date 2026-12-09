import ParrotCore
import SwiftUI
import UniformTypeIdentifiers

/// Saved routes plus GPX import and export.
struct RouteSavedSection: View {
    let session: PhoneSession
    let library: LibraryModel
    let draft: PhoneRouteDraft

    @State private var namingNew = false
    @State private var newName = ""
    @State private var renaming: SavedItem?
    @State private var renameText = ""
    @State private var isImporting = false
    @State private var importing = false
    @State private var isExporting = false
    @State private var exportDocument = RouteGPXDocument(data: Data())
    @State private var gpxMessage: String?

    private var exportPoints: [Coordinate] { draft.plannedRoute?.path ?? draft.points }
    private var canLoad: Bool { draft.canEdit }

    var body: some View {
        Section {
            Button {
                newName = "\(draft.mode.title) route, \(Date.now.formatted(date: .abbreviated, time: .omitted))"
                namingNew = true
            } label: {
                Label("Save…", systemImage: "square.and.arrow.down")
            }
            .disabled(draft.waypoints.isEmpty)

            ForEach(library.routes) { item in savedRow(item) }

            Button(importing ? "Importing…" : "Import GPX…") { isImporting = true }
                .disabled(!canLoad || importing)
            Button("Export GPX…") {
                exportDocument = RouteGPXDocument(
                    data: library.exportGPX(name: draft.mode.routeName, points: exportPoints))
                isExporting = true
            }
            .disabled(exportPoints.count < 2)

            if let gpxMessage { Text(gpxMessage).font(.footnote).foregroundStyle(.secondary) }
            if let error = library.lastError { Text(error).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Label("Saved routes (\(library.routes.count))", systemImage: "tray.full")
        }
        .listRowBackground(Color.phoneSheetCard)
        .alert("Save route", isPresented: $namingNew) {
            TextField("Name", text: $newName)
            Button("Save") {
                library.add(name: newName, content: .route(mode: draft.mode, waypoints: draft.points))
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
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.gpx]) { result in
            if case let .success(url) = result { importGPX(url) }
        }
        .fileExporter(isPresented: $isExporting, document: exportDocument, contentType: .gpx,
                      defaultFilename: draft.mode.routeName) { result in
            switch result {
            case let .success(url): gpxMessage = "Saved \(url.lastPathComponent)."
            case .failure: gpxMessage = "Parrot couldn’t write that file."
            }
        }
    }

    private func savedRow(_ item: SavedItem) -> some View {
        Button { load(item) } label: {
            HStack(spacing: 6) {
                Text(item.name).lineLimit(1)
                Spacer(minLength: 4)
                Text(item.createdAt, format: .dateTime.month(.abbreviated).day())
                    .font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(canLoad ? .primary : .secondary)
        .swipeActions(edge: .trailing) {
            Button("Delete", systemImage: "trash", role: .destructive) { library.delete(item.id) }
            Button("Rename", systemImage: "pencil") { rename(item) }.tint(Color.accentColor)
        }
        .contextMenu {
            Button("Rename…") { rename(item) }
            Button("Delete", role: .destructive) { library.delete(item.id) }
        }
        .accessibilityAction(named: "Rename") { rename(item) }
        .accessibilityAction(named: "Delete") { library.delete(item.id) }
    }

    private func rename(_ item: SavedItem) {
        renameText = item.name
        renaming = item
    }

    private func load(_ item: SavedItem) {
        guard case let .route(mode, waypoints) = item.content else { return }
        gpxMessage = nil
        draft.load(mode: mode, points: waypoints)
    }

    private func importGPX(_ url: URL) {
        importing = true
        gpxMessage = "Importing…"
        Task {
            let outcome = await Self.read(url)
            importing = false
            switch outcome {
            case nil:
                gpxMessage = "Parrot couldn’t open that file."
            case let .success(result)?:
                guard draft.load(mode: draft.mode, points: result.points) else {
                    gpxMessage = SavedLoad.blockedMessage
                    return
                }
                gpxMessage = result.notice ?? result.name.map { "Loaded “\($0)” (\(result.points.count) points)." }
                    ?? "Loaded \(result.points.count) points."
            case let .failure(error)?:
                switch error {
                case let .invalid(message), let .tooLarge(message): gpxMessage = message
                }
            }
        }
    }

    /// Reads, parses and simplifies off the main thread.
    private static func read(_ url: URL) async -> Result<LibraryModel.RouteImport, GPXError>? {
        await Task.detached { () -> Result<LibraryModel.RouteImport, GPXError>? in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = ParrotLog.optional(.route, "RouteSavedSection.read", operation: { try Data(contentsOf: url) }) else { return nil }
            do throws(GPXError) {
                return .success(try LibraryModel.routeImport(gpx: GPX(), from: data))
            } catch {
                ParrotLog.failure(.route, "RouteSavedSection.read", error)
                return .failure(error)
            }
        }.value
    }
}
