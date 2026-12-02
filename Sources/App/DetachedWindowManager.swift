import AppKit
import SwiftUI

/// Manages presenting Hog Hunter as a standalone, standard macOS window when
/// detached from the menu bar.
@MainActor
final class DetachedWindowManager {
    static let shared = DetachedWindowManager()

    private var window: NSWindow?

    private init() {}

    enum Destination { case activity, cleaner, drives }
    @Published private(set) var destination: Destination?

    /// Opens or brings forward the dashboard without resetting the current page.
    func openDetachedWindow(store: HogStore) {
        show(store: store)
    }

    func openActivity(store: HogStore) {
        show(store: store, destination: .activity)
    }

    func openCleaner(store: HogStore) {
        show(store: store, destination: .cleaner)
    }

    /// Storage › Drives & Folders, for an issue about an external drive.
    func openDrives(store: HogStore) {
        show(store: store, destination: .drives)
    }

    private func show(store: HogStore, destination: Destination? = nil) {
        self.destination = destination
        if let existing = window {
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let size = NSSize(width: HogHunterPanel.dashboardWidth, height: HogHunterPanel.dashboardHeight)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.title = "Hog Hunter"
        win.contentMinSize = NSSize(width: HogHunterPanel.dashboardMinimumWidth, height: 580)

        let rootView = HogHunterPanel()
            .environmentObject(store)
        win.contentViewController = NSHostingController(rootView: rootView)
        win.setContentSize(size)
        win.center()

        AppActivationManager.shared.registerWindow(win, role: .auxiliary)

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.window = nil
                self?.destination = nil
            }
        }

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        AppActivationManager.shared.updatePolicy()
        self.window = win
    }

    /// Closes the detached standalone window (e.g. when re-attaching to the menu bar).
    func closeDetachedWindow() {
        window?.close()
        window = nil
        AppActivationManager.shared.updatePolicy()
    }
}
