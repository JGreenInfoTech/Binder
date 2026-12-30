import AppKit
import BinderCore
import SwiftUI

@MainActor
final class BinderAppDelegate: NSObject, NSApplicationDelegate {
    private var appState: BinderAppState!
    private var capturePanelController: CapturePanelController!
    private var reviewPanelController: ReviewPanelController!
    private var menuBarController: MenuBarController!
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = BinderStore()
        try? store.initializeIfNeeded()

        // Enforce single running instance so a second Binder.app never runs a duplicate ProposalWatcher.
        let lock: AppLock
        do {
            lock = try AppLock.acquire(at: store.appLockURL, quietMode: false)
        } catch {
            let probe = AppLock.inspect(at: store.appLockURL)
            if let existingPID = probe.state?.pid,
               let running = NSRunningApplication(processIdentifier: existingPID) {
                running.activate()
            }
            NSApp.terminate(nil)
            return
        }

        appState = BinderAppState(existingLock: lock)
        appState.applyDockVisibility()
        capturePanelController = CapturePanelController(appState: appState)
        reviewPanelController = ReviewPanelController(watcher: appState.proposalWatcher)

        menuBarController = MenuBarController(
            appState: appState,
            onCapture: { [weak self] in self?.triggerSelectionCapture() },
            onOpenMainWindow: { [weak self] in self?.showMainWindow() },
            onOpenReviewPanel: { [weak self] in self?.reviewPanelController.show() },
            onOpenSettings: { [weak self] in self?.showSettingsWindow() },
            onFileDropped: { [weak self] url in self?.capturePanelController.show(droppedFileURL: url) },
            onJumpToSection: { [weak self] project, section in
                self?.openProjectSection(project: project, section: section)
            }
        )

        appState.onDueStatusChanged = { [weak self] in
            self?.menuBarController?.refreshStatus()
        }
        appState.dueNotificationManager.onSelectDueSection = { [weak self] project, section in
            self?.openProjectSection(project: project, section: section)
        }
        appState.dueNotificationManager.installDelegateIfAvailable()
        appState.proposalWatcher.onPendingCountChanged = { [weak self] count in
            self?.menuBarController.updateBadge(pendingCount: count)
        }
        appState.proposalWatcher.onNewReviewItemArrived = { [weak self] in
            self?.reviewPanelController.show()
        }
        menuBarController.updateBadge(pendingCount: appState.proposalWatcher.pendingItems.count)

        appState.hotKeyManager.register(action: .captureSelection) { [weak self] in
            self?.triggerSelectionCapture()
        }
        appState.hotKeyManager.register(action: .openBinder) { [weak self] in
            self?.showMainWindow()
        }

        // Register macOS Services provider for right-click "Services -> Add ... to Binder".
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        if !AccessibilityHelper.isTrusted {
            AccessibilityHelper.requestPermissionPrompt()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let first = urls.first {
            capturePanelController.show(droppedFileURL: first)
        }
    }

    @objc func addToBinder(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let first = urls.first {
            capturePanelController.show(droppedFileURL: first)
            return
        }
        if let png = pboard.data(forType: .png) {
            capturePanelController.show(captured: CapturedInput(imageData: png, sourceApp: "Services"))
            return
        }
        if let tiff = pboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            capturePanelController.show(captured: CapturedInput(imageData: png, sourceApp: "Services"))
            return
        }
        if let text = pboard.string(forType: .string), !text.isEmpty {
            capturePanelController.show(captured: CapturedInput(
                text: text,
                sourceApp: "Services",
                secretWarning: SecretDetector.detect(in: text)
            ))
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.shutdown()
    }

    private func triggerSelectionCapture() {
        Task { @MainActor in
            let captured = await SelectionReader.captureCurrentSelection()
            capturePanelController.show(captured: captured)
        }
    }

    private func openProjectSection(project: String, section: String) {
        showMainWindow()
        appState.requestJumpToSection(project: project, section: section)
    }

    private func showMainWindow() {
        appState.refreshAll()
        if let window = mainWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1120, height: 760)
        let width = max(BinderTheme.mainWindowMinWidth, min(1120, screen.width - 40))
        let height = max(BinderTheme.mainWindowMinHeight, min(720, screen.height - 80))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Binder"
        window.center()
        window.setFrameAutosaveName("BinderWorkspace")
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainWindowView(appState: appState))
        self.mainWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func showSettingsWindow() {
        if let window = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Binder Settings"
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(appState: appState))
        self.settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

// Read metadata before another build can replace the bundle on disk.
_ = BinderBuild.current
let app = NSApplication.shared
let delegate = BinderAppDelegate()
app.delegate = delegate
app.run()
