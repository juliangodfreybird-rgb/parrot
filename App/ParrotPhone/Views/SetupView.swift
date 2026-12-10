import SwiftUI

struct SetupView: View {
    var model: PhoneSession
    var store: PairingStore = .shared
    var showsDone = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(SetupVPN.confirmationKey) private var vpnConfirmed = false
    @AppStorage("setup.developerModeConfirmed") private var developerModeConfirmed = false
    @State private var vpnDetected = false
    @State private var isTesting = false
    @State private var testResult: PhoneConnectionStatus?

    private static let connectionFailure = "Parrot couldn’t connect. Check LocalDevVPN, your pairing file, and Developer Mode, then try again."

    private var developerModeOn: Bool {
        model.control.developerModeEnabled ?? developerModeConfirmed
    }

    private var connectionTestInProgress: Bool { isTesting || model.control.isTestingConnection }

    var body: some View {
        List {
            section(1, title: "Turn on LocalDevVPN", complete: vpnDetected || vpnConfirmed) {
                Text("Install LocalDevVPN, open it, and turn it on. Then come back to Parrot.")
                    .foregroundStyle(.secondary)
                Button("Search the App Store", systemImage: "arrow.up.right") { findLocalDevVPN() }
                    .buttonStyle(.borderless)
                    .fontWeight(.semibold)
                if vpnDetected {
                    Label("VPN detected", systemImage: "checkmark.shield")
                        .foregroundStyle(.secondary)
                } else {
                    Toggle("I turned it on", isOn: $vpnConfirmed)
                        .onChange(of: vpnConfirmed) { _, value in
                            ParrotLog.write(.settings, "vpnConfirmed=\(value)")
                        }
                }
            }
            section(2, title: "Import a pairing file", complete: store.identity != nil) {
                Text("On your Mac, open iloader → Manage Pairing File → Export, then AirDrop it to this iPhone.")
                    .foregroundStyle(.secondary)
                SetupPairingActions(store: store)
            }
            section(3, title: "Turn on Developer Mode", complete: developerModeOn) {
                Text("On this iPhone, open Settings → Privacy & Security → Developer Mode. Turn it on, restart, and confirm when asked.")
                    .foregroundStyle(.secondary)
                if model.control.developerModeEnabled == true {
                    Label("Developer Mode is on", systemImage: "checkmark.shield")
                        .foregroundStyle(.secondary)
                } else if model.control.developerModeEnabled == false {
                    Label("Developer Mode is off", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                } else {
                    Toggle("I turned it on", isOn: $developerModeConfirmed)
                        .onChange(of: developerModeConfirmed) { _, value in
                            ParrotLog.write(.settings, "developerModeConfirmed=\(value)")
                        }
                }
            }
            section(4, title: "Test the connection", complete: testResult == .ready && model.isConnected) {
                if connectionTestInProgress {
                    ProgressView(model.control.setupMessage ?? "Testing this iPhone…")
                } else if testResult == .ready, model.isConnected {
                    Text("Parrot is ready to change this iPhone’s location.")
                } else if let message = model.control.setupMessage, testResult != nil {
                    Text(message)
                } else if testResult == .notConnected {
                    Text(Self.connectionFailure)
                } else {
                    Text("Check that Parrot can connect to this iPhone.")
                        .foregroundStyle(.secondary)
                }
                Text("Parrot downloads Apple’s developer disk image (about 20 MB) from GitHub the first time it’s needed.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Test connection") {
                    guard !connectionTestInProgress else { return }
                    isTesting = true
                }
                .buttonStyle(ParrotPrimaryButtonStyle())
                .disabled(connectionTestInProgress)
                if !connectionTestInProgress, testResult == .notConnected {
                    ShareLink(item: DiagnosticsExport(header: DiagnosticsExport.deviceHeader),
                              preview: SharePreview("Export activity log")) {
                        Label("Export activity log", systemImage: "square.and.arrow.up")
                    }
                    .font(.footnote)
                    .buttonStyle(.borderless)
                }
            }
        }
        .listSectionSpacing(20)
        .navigationTitle("Set up Parrot")
        .toolbar {
            if showsDone { Button("Done") { dismiss() } }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            for await value in SetupVPN.changes() { vpnDetected = value }
        }
        .task(id: isTesting) {
            guard isTesting else { return }
            defer { isTesting = false }
            ParrotLog.write(.ui, "Setup connection test started")
            let revision = store.revision
            let result = await model.control.testConnection()
            guard !Task.isCancelled else {
                ParrotLog.write(.ui, "Setup connection test view dismissed", level: .debug)
                return
            }
            if revision == store.revision {
                testResult = result
                if result == .ready {
                    ParrotLog.write(.ui, "Setup connection test succeeded")
                } else {
                    ParrotLog.write(.ui, "Setup connection test failed: \(model.control.setupMessage ?? Self.connectionFailure)",
                                    level: .error)
                }
            }
        }
        .onChange(of: store.revision) { testResult = nil }
    }

    private func section<Content: View>(_ number: Int, title: String, complete: Bool,
                                        @ViewBuilder content: () -> Content) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if complete {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(ParrotPalette.accent)
                            .accessibilityLabel("Complete")
                    } else {
                        Text("\(number)")
                            .font(.caption.weight(.bold))
                            .frame(width: 24, height: 24)
                            .foregroundStyle(ParrotPalette.accent)
                            .background(ParrotPalette.accent.opacity(0.15), in: Circle())
                            .accessibilityLabel("Step \(number)")
                    }
                    Text(title).font(.headline)
                }
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                .font(.subheadline)
            }
            .padding(.vertical, 5)
        }
    }

    private func findLocalDevVPN() {
        let search = URL(string: "itms-apps://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/search?media=software&term=LocalDevVPN")!
        let listing = URL(string: "https://apps.apple.com/app/id6755608044")!
        openURL(search) { accepted in
            if !accepted { openURL(listing) }
        }
    }
}
