import SwiftUI

struct ParrotMenu: View {
    let model: AppModel
    let installer: InstallerModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.phoneDescription)
        Text(model.connectionDescription)
        Text(model.activityDescription)
        if let location = model.confirmedLocation {
            Text("Current place: \(location.pin.name)")
        }
        Divider()
        if model.connectionNeedsReconnect {
            Button("Reconnect") {
                Task { await model.reconnectPhone() }
            }
            .disabled(model.checkingPhones)
        }
        if model.showsRouteStop {
            Button(model.stopTitle) {
                Task { await model.stopRoute() }
            }
            .disabled(!model.canStopRoute)
        }
        Button("Restore real location") {
            Task { await model.restoreRealLocation() }
        }
        .disabled(model.restoreUnavailable != nil)
        Button("Install on iPhone…") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
            installer.show()
        }
        Button("Open Parrot") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit Parrot") { NSApp.terminate(nil) }
    }
}

struct ParrotCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let model: AppModel
    let installer: InstallerModel
    @FocusedValue(\.parrotSearch) private var focusSearch

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Install on iPhone…") {
                openWindow(id: "main")
                installer.show()
            }
        }
        CommandMenu("Location") {
            Button("Find a place") { focusSearch?() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(focusSearch == nil)

            Button("Teleport here") {
                guard let pin = model.selectedPin else { return }
                Task { await model.teleport(to: pin.coordinate) }
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(focusSearch == nil || model.teleportUnavailable != nil)

            if model.showsRouteStop {
                Button(model.stopTitle) {
                    Task { await model.stopRoute() }
                }
                .disabled(!model.canStopRoute)
            }

            Button("Restore real location") {
                Task { await model.restoreRealLocation() }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.restoreUnavailable != nil)
        }
    }
}
