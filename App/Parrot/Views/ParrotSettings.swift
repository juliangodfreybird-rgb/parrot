import AppKit
import ParrotCore
import SwiftUI

struct ParrotSettings: View {
    let model: AppModel
    @Bindable var route: RouteModel
    let cellTowers: any CellTowerData
    let testTowerToken: (@Sendable (String) async throws(ParrotError) -> Void)?

    @AppStorage("activityLog") private var activityLog = true
    @State private var token = ""
    @State private var tokenSaved = false
    @State private var countryCode = ""
    @State private var installed: [CellTowerCountry] = []
    @State private var progress: Double?
    @State private var downloadTask: Task<Void, Never>?
    @State private var downloadID: UUID?
    @State private var isCancelling = false
    @State private var changingTowers = false
    @State private var testingToken = false
    @State private var tokenVerified = false
    @State private var error: ParrotError?

    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }

    private func creditLink(_ title: String, _ url: String) -> some View {
        Link(destination: URL(string: url)!) {
            Label(title, systemImage: "arrow.up.right")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        Form {
            Section("iPhone connection") {
                ConnectionServiceControls(model: model, inSettings: true)
            }
            Section("Route") {
                Picker("Units", selection: $route.units) {
                    ForEach(RouteUnits.allCases) { units in
                        Text(units.speedLabel).tag(units)
                    }
                }
                Toggle("Advanced controls", isOn: $route.advancedControls)
            }

            if route.advancedControls, let cache = model.ambient.townCache {
                TownDownloadsSection(cache: cache, area: model.ambient.townDownloadArea,
                                     realRoadsAllowed: route.followRealRoads == true)
            }

            Section("Cell towers") {
                Text("Parrot can use the free OpenCelliD cell-tower map to estimate signal more accurately. Your route is never sent to OpenCelliD — Parrot downloads the towers for a country once and looks everything up on this Mac.")
                    .fixedSize(horizontal: false, vertical: true)
                Link(destination: URL(string: "https://opencellid.org")!) {
                    Label("Sign up at OpenCelliD", systemImage: "arrow.up.right")
                }
                .buttonStyle(.bordered)

                tokenControls
                    .disabled(changingTowers || testingToken || downloadTask != nil)
                if tokenVerified {
                    Label("OpenCelliD accepted the token", systemImage: "checkmark.circle")
                }
                downloadControls
                ForEach(installed) { country in
                    installedRow(country)
                }

                if let error {
                    Label(error.message, systemImage: "exclamationmark.circle")
                        .foregroundStyle(ParrotPalette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Cell data © OpenCelliD contributors, CC BY-SA 4.0")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("About & credits") {
                Toggle("Activity log", isOn: Binding(get: { activityLog }, set: { enabled in
                    ParrotLog.isFileLoggingEnabled = enabled
                    activityLog = enabled
                }))
                Button("Export activity log", action: exportDiagnostics)
                Button("Clear activity log", role: .destructive, action: clearDiagnostics)
                LabeledContent("Parrot", value: "Version \(Self.versionText)")
                Text("Parrot is free software (MIT). It uses these open projects and data sources:")
                    .fixedSize(horizontal: false, vertical: true)
                creditLink("Map data © OpenStreetMap contributors (ODbL), via Valhalla and Overpass", "https://www.openstreetmap.org/copyright")
                creditLink("Cell-tower data © OpenCelliD contributors (CC BY-SA 4.0)", "https://opencellid.org")
                creditLink("pymobiledevice3 (GPL-3.0), run as a separate process", "https://github.com/doronz88/pymobiledevice3")
                creditLink("python-build-standalone", "https://github.com/astral-sh/python-build-standalone")
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 600)
        .task { await model.refreshConnectionStatus() }
        .task {
            changingTowers = true
            tokenSaved = await cellTowers.hasToken()
            await refreshCountries()
            changingTowers = false
        }
        .onDisappear { token = "" }
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Parrot-Activity-Log.txt"
        guard panel.runModal() == .OK, let destination = panel.url, let file = ParrotLog.file else { return }
        do {
            let header = "Parrot \(Self.versionText) | macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
            try file.snapshot(header: header).write(to: destination, options: .atomic)
            ParrotLog.write(.ui, "Diagnostics exported")
        } catch {
            ParrotLog.failure(.ui, "Diagnostics export failed", error)
            NSAlert(error: error).runModal()
        }
    }

    private func clearDiagnostics() {
        do {
            try ParrotLog.file?.clear()
        } catch {
            ParrotLog.failure(.ui, "Diagnostics clear failed", error)
            NSAlert(error: error).runModal()
        }
    }

    private var tokenControls: some View {
        HStack {
            if tokenSaved {
                Label("Token saved", systemImage: "checkmark.circle")
                Spacer()
                Button("Remove", role: .destructive) { saveToken(nil) }
                    .accessibilityLabel("Remove access token")
            } else {
                SecureField("Access token", text: $token)
                    .onChange(of: token) { tokenVerified = false }
                Button("Save") { saveToken(token) }
                    .disabled(trimmedToken.isEmpty)
                if let testTowerToken {
                    Button(testingToken ? "Testing…" : "Test token") { testToken(using: testTowerToken) }
                        .disabled(trimmedToken.isEmpty)
                        .help("Uses one cell lookup without spending a file download.")
                }
            }
        }
    }

    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var downloadableCountries: [CellTowerCountry] {
        cellTowers.availableCountries.filter { country in !installed.contains { $0.id == country.id } }
    }

    private var downloadControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Country", selection: $countryCode) {
                    if downloadableCountries.isEmpty { Text("No countries available").tag("") }
                    ForEach(downloadableCountries) { country in
                        Text(country.name).tag(country.id)
                    }
                }
                .disabled(changingTowers || downloadTask != nil || downloadableCountries.isEmpty)
                Button("Download towers", action: startDownload)
                    .disabled(!tokenSaved || countryCode.isEmpty || downloadTask != nil || changingTowers)
            }
            if downloadTask != nil {
                HStack {
                    if let progress {
                        ProgressView(value: progress) { Text("Downloading towers…") }
                    } else {
                        ProgressView { Text("Preparing download…") }
                    }
                    Button(isCancelling ? "Cancelling…" : "Cancel") {
                        isCancelling = true
                        downloadTask?.cancel()
                    }
                    .disabled(isCancelling)
                }
            }
        }
    }

    private func installedRow(_ country: CellTowerCountry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(country.name)
                HStack(spacing: 6) {
                    if let count = country.towerCount { Text("\(count.formatted()) towers") }
                    if let date = country.downloadedAt { Text(date, format: .dateTime.year().month().day()) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let missing = country.missingMobileCountryCodes, !missing.isEmpty {
                    let total = country.mobileCountryCodes.count
                    let codes = missing.map(String.init).joined(separator: ", ")
                    Text("Installed \(total - missing.count) of \(total) \(country.isoCode) regions — OpenCelliD has no data for \(codes)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Button("Remove", role: .destructive) {
                changingTowers = true
                error = nil
                Task {
                    await cellTowers.remove(countryCode: country.id)
                    await refreshCountries()
                    changingTowers = false
                }
            }
            .accessibilityLabel("Remove towers for \(country.name)")
            .disabled(changingTowers || downloadTask != nil)
        }
    }

    private func saveToken(_ value: String?) {
        changingTowers = true
        error = nil
        tokenVerified = false
        token = ""
        Task {
            defer { changingTowers = false }
            do throws(ParrotError) {
                try await cellTowers.setToken(value)
                tokenSaved = await cellTowers.hasToken()
            } catch {
                ParrotLog.failure(.settings, "ParrotSettings.saveToken", error)
                self.error = error
            }
        }
    }

    private func testToken(using check: @escaping @Sendable (String) async throws(ParrotError) -> Void) {
        let candidate = trimmedToken
        testingToken = true
        tokenVerified = false
        error = nil
        Task {
            defer { testingToken = false }
            do throws(ParrotError) {
                try await check(candidate)
                tokenVerified = trimmedToken == candidate
            } catch {
                ParrotLog.failure(.settings, "ParrotSettings.testToken", error)
                if trimmedToken == candidate { self.error = error }
            }
        }
    }

    private func startDownload() {
        let id = UUID()
        let code = countryCode
        downloadID = id
        error = nil
        progress = nil
        downloadTask = Task {
            defer {
                downloadID = nil
                downloadTask = nil
                isCancelling = false
            }
            do throws(ParrotError) {
                try await cellTowers.download(countryCode: code) { value in
                    Task { @MainActor in
                        guard downloadID == id, !isCancelling else { return }
                        progress = value
                    }
                }
            } catch {
                ParrotLog.failure(.settings, "ParrotSettings.startDownload", error)
                if !Task.isCancelled { self.error = error }
            }
            await refreshCountries()
        }
    }

    private func refreshCountries() async {
        installed = await cellTowers.installedCountries()
        if !downloadableCountries.contains(where: { $0.id == countryCode }) {
            countryCode = downloadableCountries.first?.id ?? ""
        }
    }
}
