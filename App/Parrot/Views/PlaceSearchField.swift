import SwiftUI

struct PlaceSearchField: View {
    let prompt: String
    let focusRequest: Int
    let onChoose: (MapPin) -> Void

    @State private var search = PlaceSearch()
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(prompt, text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit(resolveQuery)
                if search.isSearching {
                    ProgressView().controlSize(.small).accessibilityLabel("Searching for place")
                } else if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(8)
            .background(.background, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary) }
            .onChange(of: query) { _, text in search.update(text) }

            if let message = search.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if searchFocused {
                ForEach(Array(search.suggestions.enumerated()), id: \.offset) { _, suggestion in
                    Button {
                        Task {
                            if let pin = await search.resolve(suggestion) { finishSearch(with: pin) }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.title).lineLimit(1)
                            if !suggestion.subtitle.isEmpty {
                                Text(suggestion.subtitle).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .onChange(of: focusRequest, initial: true) { _, request in
            if request > 0 { searchFocused = true }
        }
        .onDisappear { search.cancel() }
    }

    private func resolveQuery() {
        Task {
            if let pin = await search.resolve(query) { finishSearch(with: pin) }
        }
    }

    private func finishSearch(with pin: MapPin) {
        query = ""
        searchFocused = false
        onChoose(pin)
    }
}
