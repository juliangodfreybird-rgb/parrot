import ParrotCore
import SwiftUI

/// One favourite spot: name, remove, hearts for how much they like it, outside-circle warning.
struct WanderFavoriteRow: View {
    let ambient: AmbientModel
    let spot: FavoriteSpot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "star.fill").foregroundStyle(ParrotPalette.favorite).accessibilityHidden(true)
                TextField("Name (for example, Café)", text: Binding(
                    get: { spot.name ?? "" }, set: { ambient.renameFavorite(spot.id, to: $0) }))
                Button {
                    ambient.removeFavorite(spot.id)
                } label: {
                    Image(systemName: "xmark.circle").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(spot.name ?? "favourite spot")")
            }
            HStack(spacing: 2) {
                Text("How much they like it").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                ForEach(1...5, id: \.self) { value in
                    Button {
                        ambient.setWeight(spot.id, to: value)
                    } label: {
                        Image(systemName: value <= spot.weight ? "heart.fill" : "heart")
                            .foregroundStyle(value <= spot.weight ? ParrotPalette.activity : Color.secondary)
                            .frame(minWidth: 32, minHeight: 36)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("\(value) out of 5")
                }
            }
            .accessibilityElement(children: .contain)
            if ambient.isOutsideWander(spot) {
                Label("This spot is outside the area", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(ParrotPalette.warning)
            }
        }
    }
}
