import CoreLocation
import ParrotCore
import SwiftUI

struct TownDownloadsSection: View {
    let cache: TownCache
    let area: WanderArea?
    let realRoadsAllowed: Bool

    @State private var towns: [TownCache.Town] = []
    @State private var progress: Double?
    @State private var message: String?

    var body: some View {
        Section("Downloaded towns") {
            Button("Download current wander area") {
                guard let area = downloadableArea, realRoadsAllowed, progress == nil else { return }
                progress = 0
                message = nil
                Task { await download(area) }
            }
            .disabled(downloadableArea == nil || !realRoadsAllowed || progress != nil)
            if let progress {
                ProgressView(value: progress) {
                    Text("Downloading town…")
                }
            }
            if let message {
                Text(message).foregroundStyle(.secondary)
            } else if !realRoadsAllowed {
                Text("Turn on Use real roads to download a town.").foregroundStyle(.secondary)
            } else if area != nil, downloadableArea == nil {
                Text("Choose a Town area up to 3 km in radius.").foregroundStyle(.secondary)
            }
            ForEach(towns) { town in
                #if os(iOS)
                townLabel(town)
                    .swipeActions {
                        Button("Delete", role: .destructive) { Task { await delete(town) } }
                    }
                #else
                HStack {
                    townLabel(town)
                    Spacer()
                    Button("Delete", role: .destructive) { Task { await delete(town) } }
                }
                #endif
            }
        }
        .task { towns = await cache.list() }
    }

    private var downloadableArea: WanderArea? {
        guard let area, area.radiusMeters <= 3_000 else { return nil }
        return area
    }

    private func townLabel(_ town: TownCache.Town) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(town.name)
            Text("\(ByteCountFormatter.string(fromByteCount: town.bytes, countStyle: .file)) · \(town.downloadedAt.formatted(date: .abbreviated, time: .omitted))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func download(_ area: WanderArea) async {
        defer { progress = nil }
        do {
            try await cache.download(area: area) { fraction in
                await MainActor.run { progress = fraction }
            }
            towns = await cache.list()
        } catch {
            message = (error as? ParrotError)?.message ?? "Couldn’t download this town."
        }
    }

    private func delete(_ town: TownCache.Town) async {
        do {
            try await cache.delete(town)
            towns = await cache.list()
            message = nil
        } catch {
            message = "Couldn’t delete this town."
        }
    }
}

@MainActor
enum AppleReverseGeocoding {
    static func placemark(at coordinate: Coordinate) async -> CLPlacemark? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let geocoder = CLGeocoder()
        let started = ContinuousClock.now
        ParrotLog.write(.network, "Apple reverse geocoding started")
        let placemark = await ParrotLog.optionalAsync(.network, "Apple reverse geocoding") {
            try await geocoder.reverseGeocodeLocation(location).first
        }
        ParrotLog.write(.network, "Apple reverse geocoding result=\(placemark != nil) duration=\(started.duration(to: .now))")
        return placemark
    }
}
