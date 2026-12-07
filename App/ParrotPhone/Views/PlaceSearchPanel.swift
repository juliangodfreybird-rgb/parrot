import ParrotCore
import SwiftUI

/// The search bar shared by every tab. Search places or type "lat, lon".
/// While results (or a message) are showing, `isShowingResults` is true and the root hides the tab's content.
struct PlaceSearchPanel: View {
    let search: any PlaceSearching
    let prompt: String
    let onChoose: (PlaceResult) -> Void
    let onFocus: () -> Void
    let isCompact: Bool
    let showsSheetDetails: Bool
    @Binding var isShowingResults: Bool

    @State private var query = ""
    @State private var results: [PlaceResult] = []
    @State private var message: String?
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 4) {
            field.padding(.horizontal, 18)
            if !results.isEmpty || message != nil {
                List {
                    if !results.isEmpty {
                        Section("Search results") {
                            ForEach(results) { result in
                                Button { choose(result) } label: { resultLabel(result) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }
                .listStyle(.insetGrouped)
                .contentMargins(.top, 6, for: .scrollContent)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .phoneTabBarScrollClearance()
            }
        }
        .onChange(of: focused) { _, isFocused in if isFocused { onFocus() } }
        .onChange(of: isCompact) { _, compact in if compact { focused = false } }
        .onChange(of: showsSheetDetails) { _, visible in if !visible { focused = false } }
        .onChange(of: query) { _, _ in clearResults() }
        .onChange(of: !results.isEmpty || message != nil, initial: true) { _, showingResults in
            if isShowingResults != showingResults { isShowingResults = showingResults }
        }
        .onDisappear {
            searchTask?.cancel()
            if isShowingResults { isShowingResults = false }
        }
    }

    private var field: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(prompt, text: $query, prompt: Text(prompt).foregroundStyle(.secondary))
                .focused($focused)
                .submitLabel(.search)
                .onSubmit(performSearch)
            if isSearching {
                ProgressView().controlSize(.small).accessibilityLabel("Searching for place")
            } else if !query.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
    }

    private func resultLabel(_ result: PlaceResult) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(result.name)
            if !result.subtitle.isEmpty {
                Text(result.subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func clearResults() {
        searchTask?.cancel()
        isSearching = false
        results = []
        message = nil
    }

    private func choose(_ place: PlaceResult) {
        focused = false
        query = ""
        clearResults()
        onChoose(place)
    }

    private func performSearch() {
        searchTask?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]) {
            let coordinate = Coordinate(latitude: latitude, longitude: longitude)
            if coordinate.isValid {
                choose(PlaceResult(name: "Dropped pin", subtitle: "", coordinate: coordinate))
            } else {
                message = "Enter a valid latitude and longitude."
            }
            return
        }
        focused = false
        isSearching = true
        searchTask = Task {
            defer { if !Task.isCancelled { isSearching = false } }
            do {
                let matches = try await search.search(text)
                guard !Task.isCancelled else { return }
                results = matches
                message = matches.isEmpty ? "No places found." : nil
            } catch {
                if !Task.isCancelled { message = "Couldn’t search for places. Try again." }
            }
        }
    }
}
