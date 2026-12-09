import AppKit
import ParrotCore
import SwiftUI

@main
struct ParrotApp: App {
    @NSApplicationDelegateAdaptor(ParrotAppDelegate.self) private var delegate
    private let model: AppModel
    private let cellTowers: any CellTowerData
    private let testTowerToken: (@Sendable (String) async throws(ParrotError) -> Void)?

    init() {
        ParrotLog.configure(fileURL: URL.applicationSupportDirectory.appending(path: "Parrot/Diagnostics/parrot.log"),
                            fileLoggingEnabled: UserDefaults.standard.object(forKey: "activityLog") as? Bool ?? true)
        ParrotLog.write(.lifecycle, "macOS app launched")
        let services = ServiceFactory.make()
        cellTowers = services.cellTowers
        testTowerToken = services.testTowerToken
        model = AppModel(locationService: services.location, tunnel: services.tunnel,
                         routePlanner: services.routePlanner, routePlayer: services.routePlayer,
                         signalEstimator: services.signalEstimator, routeConsent: services.routeConsent,
                         townCache: services.townCache)
    }

    var body: some Scene {
        Window("Parrot", id: "main") {
            MainWindow(model: model)
                .onAppear { delegate.startPolling(model: model) }
        }
        .defaultSize(width: 1050, height: 690)
        .windowResizability(.contentMinSize)
        .commands { ParrotCommands(model: model) }

        Settings {
            ParrotSettings(model: model, route: model.route, cellTowers: cellTowers, testTowerToken: testTowerToken)
        }

        MenuBarExtra("Parrot", systemImage: "location.circle") {
            ParrotMenu(model: model)
        }
    }
}

@MainActor
final class ParrotAppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel?
    private var polling: Task<Void, Never>?
    private var waitingForCleanup = false

    func startPolling(model: AppModel) {
        guard polling == nil else { return }
        self.model = model
        polling = Task { await model.pollWhileRunning() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        ParrotLog.write(.lifecycle, "macOS app active")
    }

    func applicationDidResignActive(_ notification: Notification) {
        ParrotLog.write(.lifecycle, "macOS app inactive")
    }

    func applicationDidHide(_ notification: Notification) {
        ParrotLog.write(.lifecycle, "macOS app hidden")
    }

    func applicationDidUnhide(_ notification: Notification) {
        ParrotLog.write(.lifecycle, "macOS app shown")
    }

    func applicationWillTerminate(_ notification: Notification) {
        ParrotLog.write(.lifecycle, "macOS app terminating")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !waitingForCleanup else { return .terminateLater }
        waitingForCleanup = true
        polling?.cancel()
        let deadline = ContinuousClock.now + .seconds(8)
        let progress = model.heldLocation.map { _ in showRestoringLocation() }
        Task {
            let restored = await model.shutdown(deadline: deadline)
            progress?.orderOut(nil)
            if !restored {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Parrot couldn’t confirm your real location was restored"
                alert.informativeText = model.lastError == AppModel.restoreUnconfirmed
                    ? AppModel.restoreUnconfirmed.message : "Restart your iPhone to return to your real location."
                alert.addButton(withTitle: "Quit Parrot")
                alert.runModal()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func showRestoringLocation() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 310, height: 70),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        panel.title = "Parrot"
        panel.isReleasedWhenClosed = false
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let stack = NSStackView(views: [spinner, NSTextField(labelWithString: "Restoring your real location…")])
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let content = panel.contentView {
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            ])
        }
        panel.center()
        panel.orderFrontRegardless()
        return panel
    }
}

extension View {
    func allowsQuitWhilePresented() -> some View {
        background(SheetTerminationBehavior().accessibilityHidden(true))
    }
}

private struct SheetTerminationBehavior: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { SheetView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class SheetView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.preventsApplicationTerminationWhenModal = false
        }
    }
}
