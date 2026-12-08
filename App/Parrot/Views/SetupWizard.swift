import SwiftUI

struct SetupWizard: View {
    let model: AppModel
    let installOnIPhone: () -> Void
    let close: () -> Void
    @State private var hasStepsBelow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Label("Set up your iPhone", systemImage: "iphone")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(ready ? "Your iPhone is ready to teleport." : "Follow each step to get ready to teleport.")
                    .foregroundStyle(.secondary)
                if model.phones.count > 1 {
                    PhonePicker(model: model)
                }
            }
            .padding(20)

            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if let uncertainty = model.locationUncertainty {
                        ErrorBanner(message: uncertainty.message)
                    }
                    if let error = model.lastError {
                        ErrorBanner(message: error.message) { model.lastError = nil }
                    }
                    step(1, "Set up the iPhone connection", icon: "link",
                         complete: model.connectionReady && !model.connectionNeedsReconnect,
                         active: !model.connectionReady || model.connectionNeedsReconnect) {
                        connectionInstructions
                    }
                    step(2, "Connect and unlock your iPhone", icon: "cable.connector",
                         complete: model.selectedPhone != nil,
                         active: model.connectionReady && model.selectedPhone == nil,
                         summary: "Plug in your iPhone with a cable and unlock it.") {
                        EmptyView()
                    }
                    step(3, "Trust this Mac", icon: "hand.tap",
                         complete: paired, active: model.selectedPhone != nil && !paired) {
                        Text("Tap Trust when your iPhone asks whether to trust this computer.")
                        Text("If you don’t see the prompt, unplug and reconnect your iPhone, then unlock it. You can also open Finder, select your iPhone in the sidebar, and click Trust.")
                        Button(model.checkingPhones ? "Checking…" : "Check again") {
                            Task { await model.checkAgain() }
                        }
                        .disabled(model.checkingPhones)
                    }
                    step(4, "Turn on Developer Mode", icon: "switch.2",
                         complete: developerModeConfirmed, active: paired && !developerModeConfirmed,
                         summary: "Open Settings → Privacy & Security → Developer Mode.") {
                        developerModeInstructions
                    }
                    step(5, "Prepare developer tools", icon: "arrow.down.circle",
                         complete: toolsReady, active: paired && modeMayBeOn && !toolsReady) {
                        toolsInstructions
                    }
                    step(6, "Done", icon: "location.fill", complete: ready, active: false) {
                        EmptyView()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .onGeometryChange(for: Bool.self) { geometry in
                    guard let viewport = geometry.bounds(of: .scrollView) else { return false }
                    return geometry.size.height > viewport.maxY + 1
                } action: { hasStepsBelow = $0 }
            }
            .scrollIndicators(.visible)
            .overlay(alignment: .bottom) {
                if hasStepsBelow {
                    LinearGradient(colors: [.clear, Color(nsColor: .windowBackgroundColor)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 26)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            Divider()

            HStack {
                Button("Install on iPhone…", action: installOnIPhone)
                Spacer()
                Button(ready ? "Done" : "Close", action: close)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(ready ? .defaultAction : .cancelAction)
            }
            .padding(16)
        }
        // Leave room for the title bar and status bar at the main window’s minimum height.
        .frame(width: 550, height: 450)
    }

    private var paired: Bool { model.readiness?.paired == true }
    private var toolsReady: Bool { model.readiness?.developerToolsMounted == true }
    private var developerModeConfirmed: Bool { model.readiness?.developerModeEnabled == true }
    private var modeMayBeOn: Bool { model.readiness?.developerModeEnabled != false }
    private var ready: Bool { model.connectionReady && model.readiness?.isReady == true }

    @ViewBuilder
    private var connectionInstructions: some View {
        if model.connectionNeedsReconnect {
            Text("Parrot couldn’t reach your iPhone. Keep it unlocked and connected with a cable.")
            Button("Reconnect") {
                Task { await model.reconnectPhone() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.checkingPhones)
        } else {
            ConnectionServiceControls(model: model, inSettings: false)
        }
    }

    @ViewBuilder
    private var developerModeInstructions: some View {
        if paired, model.readiness?.developerModeEnabled == nil {
            Text("Parrot couldn’t check Developer Mode. If it’s already on, you can prepare developer tools.")
        }
        Text("Your iPhone restarts once when you turn this on.")
        VStack(alignment: .leading, spacing: 3) {
            Text("1. Turn on Developer Mode on your iPhone.")
            Text("2. After the restart, unlock your iPhone and tap Turn On.")
        }
        if !developerModeConfirmed {
            Button(model.revealingDeveloperMode ? "Looking for your iPhone…" : "Show the switch on my iPhone") {
                Task { await model.revealDeveloperMode() }
            }
            .disabled(!paired || model.revealingDeveloperMode)
            .help(paired ? "Make Developer Mode appear in your iPhone’s Settings." : "Connect your iPhone and tap Trust first.")
        }
    }

    @ViewBuilder
    private var toolsInstructions: some View {
        Text("The first download may take a few minutes.")
        if model.preparingTools {
            if let progress = model.preparationProgress {
                ProgressView("Preparing your iPhone…", value: progress)
            } else {
                ProgressView("Preparing your iPhone…").controlSize(.small)
            }
        } else if !toolsReady {
            Button("Prepare my iPhone") {
                Task { await model.prepareDeveloperTools() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!paired || !modeMayBeOn || model.connectionNeedsReconnect)
            .help(paired && modeMayBeOn ? "Get your iPhone ready to teleport." : "Connect your iPhone and turn on Developer Mode first.")
        }
    }

    private func step<Content: View>(_ number: Int, _ title: String, icon: String,
                                     complete: Bool, active: Bool,
                                     summary: String? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: active ? .top : .center, spacing: 12) {
            Text("\(number)")
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(active ? Color(.accent) : Color.secondary)
                .frame(width: 25, height: 25)
                .background(.quaternary, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Label(title, systemImage: icon)
                        .font(.headline)
                        .accessibilityLabel("Step \(number). \(title)")
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if complete {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel("Complete")
                    }
                }
                if active && !complete {
                    if let summary {
                        Text(summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    content().font(.callout)
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, active ? 8 : 3)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(active ? Color(.accent).opacity(0.09) : Color.clear)
        }
    }
}

struct ConnectionServiceControls: View {
    let model: AppModel
    let inSettings: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let action = model.connectionAction {
                ProgressView(action.progress).controlSize(.small)
                if action != .uninstall {
                    Text("Downloading and verifying Python and the connection tools can take a few minutes.")
                        .foregroundStyle(.secondary)
                }
            } else {
                controls
            }
            if let error = model.connectionError {
                Label(error.message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var controls: some View {
        switch model.tunnelStatus {
        case .notInstalled:
            installControls
        case .development:
            Text("Developer mode is using the manually started tunneld because you launched Parrot with PARROT_DEV_TUNNELD=1.")
            if inSettings { installControls }
        case .running, .installedNotResponding:
            if model.tunnelStatus == .running {
                Label("Connection service is running", systemImage: "checkmark.circle")
            } else {
                Text("The connection service is installed but isn’t responding. Repair it to restart the service and give this Mac account access.")
            }
            if inSettings, model.connectionUpdateAvailable {
                Text("An update for the connection service is available — Repair to install it")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if inSettings || model.tunnelStatus == .installedNotResponding {
                HStack {
                    Button("Repair") { Task { await model.changeConnection(.repair) } }
                    if inSettings {
                        Button("Uninstall connection service", role: .destructive) {
                            Task { await model.changeConnection(.uninstall) }
                        }
                    }
                }
                .disabled(!model.canChangeConnection)
                if model.heldLocation != nil {
                    Text("Restore your real location before changing the connection service.")
                        .foregroundStyle(.secondary)
                }
            }
        case .starting:
            ProgressView("Checking the connection service…").controlSize(.small)
        }
    }

    private var installControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Parrot downloads Python and the tools it needs to connect to a trusted iPhone over USB. macOS asks for an administrator password once to install a background service that starts automatically.")
                .fixedSize(horizontal: false, vertical: true)
            if !inSettings {
                Text("For development, launch Parrot with PARROT_DEV_TUNNELD=1 to use a manually started tunneld before the connection service is installed.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Set up iPhone connection") { Task { await model.changeConnection(.install) } }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canChangeConnection)
        }
    }
}

struct LocationNotice: View {
    let accept: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Welcome to Parrot", systemImage: "location.circle.fill")
                .font(.title2.bold())
                .foregroundStyle(Color(.accent))
                .accessibilityAddTraits(.isHeader)
            Text("Some location-based games and dating apps may ban accounts for changing their location. Use Parrot responsibly.")
            Text("Parrot doesn’t collect your data.")
            HStack {
                Spacer()
                Button("Continue to setup", action: accept)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 415)
    }
}
