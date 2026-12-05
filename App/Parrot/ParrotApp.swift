import AppKit
import SwiftUI

@main
struct ParrotApp: App {
    @NSApplicationDelegateAdaptor(ParrotAppDelegate.self) private var delegate
    private let model: AppModel

    init() {
        let (location, tunnel) = ServiceFactory.make()
        model = AppModel(locationService: location, tunnel: tunnel)
    }

    var body: some Scene {
        Window("Parrot", id: "main") {
            MainWindow(model: model)
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1050, height: 690)
        .windowResizability(.contentMinSize)
        .commands { ParrotCommands(model: model) }

        MenuBarExtra("Parrot", systemImage: "location.circle") {
            ParrotMenu(model: model)
        }
    }
}

@MainActor
final class ParrotAppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    private var waitingForCleanup = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !waitingForCleanup else { return .terminateLater }
        waitingForCleanup = true
        Task {
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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
