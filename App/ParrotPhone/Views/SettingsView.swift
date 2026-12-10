import ParrotCore
import SwiftUI

struct SettingsView: View {
    let model: PhoneSession
    @Bindable var settings: AppSettings
    let ambient: AmbientModel
    @Environment(\.dismiss) private var dismiss

    var search: any PlaceSearching = MapKitPlaceSearch()
    @State private var showsHomeSetup = false
    @State private var showsGeminiSetup = false
    @State private var geminiKeyError: String?
    @State private var geminiModel: String?
    @State private var confirmsRemoveHome = false
    @State private var showsTutorial = false
    @State private var logSize: Int?
    @State private var diagnosticsError: String?
    @State private var updatingImage = false
    @State private var downloadingImage = false
    @State private var imageProgress = 0.0
    @State private var imageMessage: String?

    private var version: String {
        let info = Bundle.main.infoDictionary
        let release = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(release) (\($0))" } ?? release
    }

    var body: some View {
        NavigationStack {
            Form {
                homeSection
                Section("General") {
                    Picker("Units", selection: $settings.unit) {
                        ForEach(SpeedUnit.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Advanced controls", isOn: $settings.advancedControls)
                    if settings.advancedControls {
                        Toggle("AI assistance", isOn: Binding(
                            get: { settings.assistantEnabled || showsGeminiSetup },
                            set: { enabled in
                                if enabled { showsGeminiSetup = true }
                                else { settings.assistantEnabled = false }
                            }
                        ))
                        if settings.assistantEnabled {
                            if let geminiModel { Text("Model: \(geminiModel)").foregroundStyle(.secondary) }
                            Button("Remove key", role: .destructive) {
                                do {
                                    try GeminiCredential.remove()
                                    settings.assistantEnabled = false
                                    geminiKeyError = nil
                                    geminiModel = nil
                                } catch {
                                    geminiKeyError = error.localizedDescription
                                }
                            }
                            if let geminiKeyError { Text(geminiKeyError).foregroundStyle(.red) }
                        }
                        Picker("Signal bars", selection: $settings.manualBars) {
                            Text("Auto").tag(0)
                            ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                        }
                    }
                }
                if settings.advancedControls {
                    Section {
                        TextField("Map pack server", text: $settings.mapPackServer)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text("Leave the server address empty to disable map packs.")
                    }
                }
                if settings.advancedControls, let cache = ambient.townCache {
                    TownDownloadsSection(cache: cache, area: ambient.townDownloadArea,
                                         realRoadsAllowed: settings.followRealRoads)
                }
                Section {
                    Toggle("Use real roads", isOn: $settings.followRealRoads)
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("Valhalla receives route waypoints, travel mode, and route shapes for road and speed data. The map pack server receives tile requests for the Town area. Overpass receives a rough area for stop signs or Town streets. Apple Maps receives the Town area for places and coordinates for walking directions when streets are unavailable. With real roads off, routes use straight lines and Town uses a download that covers the area and starting point.")
                }
                Section("iPhone connection") {
                    NavigationLink { SetupView(model: model) } label: {
                        LabeledContent("Setup", value: model.isConnected ? "Ready" : "Not finished")
                    }
                }
                Section("Help") {
                    Button { showsTutorial = true } label: {
                        Label("How Parrot works", systemImage: "questionmark.circle")
                    }
                }
                Section("Developer disk image") {
                    Button("Re-download developer disk image") { updateImage(redownload: true) }
                        .disabled(updatingImage)
                    Button("Delete downloaded image", role: .destructive) { updateImage(redownload: false) }
                        .disabled(updatingImage)
                    if downloadingImage {
                        Button("Cancel download") { model.cancelDeveloperImageDownload() }
                    }
                    if updatingImage {
                        ProgressView(value: imageProgress) {
                            Text(imageMessage ?? "Updating developer disk image…")
                        }
                    } else if let imageMessage {
                        Text(imageMessage).foregroundStyle(.secondary)
                    }
                }
                Section("Diagnostics") {
                    Toggle("Activity log", isOn: $settings.activityLog)
                        .onChange(of: settings.activityLog) { refreshLogSize() }
                    ShareLink(item: DiagnosticsExport(header: DiagnosticsExport.deviceHeader),
                              preview: SharePreview("Export activity log")) {
                        Label("Export activity log", systemImage: "square.and.arrow.up")
                    }
                    Button("Clear activity log", role: .destructive) {
                        do {
                            try ParrotLog.file?.clear()
                            diagnosticsError = nil
                        } catch {
                            diagnosticsError = "Couldn’t clear the activity log."
                            ParrotLog.write(.ui, "Clear diagnostics failed (\(ParrotLog.errorCode(error)))", level: .error)
                        }
                        refreshLogSize()
                    }
                    LabeledContent("Log size", value: logSize.map {
                        ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
                    } ?? "Unavailable")
                    if let diagnosticsError {
                        Text(diagnosticsError).foregroundStyle(.secondary)
                    }
                }
                Section("About & credits") {
                    LabeledContent("Parrot", value: "Version \(version)")
                    Text("Parrot is free software (MIT).")
                        .foregroundStyle(.secondary)
                    Link(destination: URL(string: "https://www.openstreetmap.org/copyright")!) {
                        Label("© OpenStreetMap contributors", systemImage: "arrow.up.right")
                    }
                }
            }
            .task {
                while !Task.isCancelled {
                    refreshLogSize()
                    do { try await Task.sleep(for: .seconds(2)) }
                    catch {
                        ParrotLog.failure(.ui, "SettingsView", error)
                        return
                    }
                }
            }
            .sheet(isPresented: $showsGeminiSetup, onDismiss: reconcileGeminiKey) {
                GeminiSetupSheet(isPresented: $showsGeminiSetup) {
                    settings.assistantEnabled = settings.advancedControls
                }
            }
            .task { reconcileGeminiKey() }
            .sheet(isPresented: $showsHomeSetup) {
                HomeSetupSheet(session: model, settings: settings, search: search)
            }
            .confirmationDialog("Remove Home?", isPresented: $confirmsRemoveHome, titleVisibility: .visible) {
                Button("Remove Home", role: .destructive) { settings.home = nil }
            } message: {
                Text("The Home button will go back to where you started.")
            }
            .fullScreenCover(isPresented: $showsTutorial) { TutorialView() }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func reconcileGeminiKey() {
        guard settings.assistantEnabled else { return }
        // A locked or temporarily unavailable Keychain is different from a missing item.
        do {
            geminiModel = try GeminiCredential.load()?.model
            if geminiModel == nil { settings.assistantEnabled = false }
            geminiKeyError = nil
        } catch {
            geminiKeyError = error.localizedDescription
        }
    }

    @ViewBuilder private var homeSection: some View {
        Section("Home") {
            if let home = settings.home {
                Text(home.name)
                HomeMapPreview(coordinate: home.coordinate)
                    .frame(height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                Button("Change") { showsHomeSetup = true }
                Button("Remove", role: .destructive) { confirmsRemoveHome = true }
            } else {
                Button { showsHomeSetup = true } label: {
                    HStack {
                        Image(systemName: "house.fill").foregroundStyle(ParrotPalette.parrotOrange)
                        Text("Add a home").foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .accessibilityLabel("Add a home")
            }
        }
    }

    private func updateImage(redownload: Bool) {
        updatingImage = true
        downloadingImage = redownload
        imageProgress = 0
        imageMessage = redownload ? "Downloading developer disk image…" : "Deleting downloaded image…"
        Task {
            defer {
                updatingImage = false
                downloadingImage = false
            }
            do {
                if redownload {
                    try await model.redownloadDeveloperImage { fraction in
                        await MainActor.run { imageProgress = fraction }
                    }
                    imageMessage = "Developer disk image downloaded."
                } else {
                    try await model.control.deleteDeveloperImage()
                    imageMessage = "Downloaded image deleted."
                }
            } catch is CancellationError {
                ParrotLog.failure(.ui, "SettingsView.updateImage", CancellationError())
                imageMessage = "Developer disk image download canceled."
            } catch {
                ParrotLog.failure(.ui, "SettingsView.updateImage", error)
                imageMessage = error.localizedDescription
            }
        }
    }

    private func refreshLogSize() {
        logSize = ParrotLog.optional(.ui, "SettingsView.refreshLogSize", operation: { try ParrotLog.file?.size() })
    }
}
