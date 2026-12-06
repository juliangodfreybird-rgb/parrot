import SwiftUI

struct ParrotMenu: View {
    let model: AppModel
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
                Task { await model.startConnection() }
            }
            .disabled(model.startingConnection)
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
        Button("Open Parrot") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit Parrot") { NSApp.terminate(nil) }
    }
}

struct ParrotCommands: Commands {
    let model: AppModel
    @FocusedValue(\.parrotSearch) private var focusSearch

    var body: some Commands {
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
