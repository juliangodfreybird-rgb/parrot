import AppKit
import ParrotCore
import SwiftUI
import UserNotifications

@main
struct ParrotApp: App {
    @NSApplicationDelegateAdaptor(ParrotAppDelegate.self) private var delegate
    @State private var installer = InstallerModel()
    private let model: AppModel
    private let cellTowers: any CellTowerData
    private let testTowerToken: (@Sendable (String) async throws(ParrotError) -> Void)?

    init() {
        let services = ServiceFactory.make()
        cellTowers = services.cellTowers
        testTowerToken = services.testTowerToken
        model = AppModel(locationService: services.location, tunnel: services.tunnel,
                         routePlanner: services.routePlanner, routePlayer: services.routePlayer,
                         signalEstimator: services.signalEstimator, routeConsent: services.routeConsent)
    }

    var body: some Scene {
        Window("Parrot", id: "main") {
            MainWindow(model: model, installer: installer) { openMainWindow in
                delegate.startPolling(model: model)
                delegate.startInstaller(installer, openMainWindow: openMainWindow)
            }
        }
        .defaultSize(width: 1050, height: 690)
        .windowResizability(.contentMinSize)
        .commands { ParrotCommands(model: model, installer: installer) }

        Settings {
            ParrotSettings(model: model, route: model.route, cellTowers: cellTowers, testTowerToken: testTowerToken)
        }

        MenuBarExtra("Parrot", systemImage: "location.circle") {
            ParrotMenu(model: model, installer: installer)
        }
    }
}

@MainActor
final class ParrotAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var model: AppModel?
    private var polling: Task<Void, Never>?
    private var waitingForCleanup = false
    private var installer: InstallerModel?
    private var openMainWindow: (() -> Void)?
    private var pendingRenewalDevice: String?

    func applicationWillFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let renew = UNNotificationAction(identifier: "RENEW", title: "Renew", options: .foreground)
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "PARROT_RENEWAL", actions: [renew],
                                   intentIdentifiers: [], options: [])
        ])
    }

    func startInstaller(_ installer: InstallerModel, openMainWindow: @escaping () -> Void) {
        self.installer = installer
        self.openMainWindow = openMainWindow
        if let device = pendingRenewalDevice {
            pendingRenewalDevice = nil
            installer.show(targetDevice: device)
        }
        installer.startPolling()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == "RENEW" || response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let device = response.notification.request.content.userInfo["device"] as? String else { return }
        await openRenewal(device: device)
    }

    private func openRenewal(device: String) {
        if let installer { installer.show(targetDevice: device) }
        else { pendingRenewalDevice = device }
        openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    func startPolling(model: AppModel) {
        guard polling == nil else { return }
        self.model = model
        polling = Task { await model.pollWhileRunning() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !waitingForCleanup else { return .terminateLater }
        waitingForCleanup = true
        polling?.cancel()
        let deadline = ContinuousClock.now + .seconds(8)
        let progress = model.heldLocation.map { _ in showRestoringLocation() }
        Task {
            async let installedCleanup: Void? = installer?.shutdown(deadline: deadline)
            let restored = await model.shutdown(deadline: deadline)
            _ = await installedCleanup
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
