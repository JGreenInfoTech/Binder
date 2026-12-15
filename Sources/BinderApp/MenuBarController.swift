import AppKit
import Foundation

/// Invisible drop overlay mounted on the NSStatusItem button so users can drag
/// files directly onto the menu bar icon to capture them into a project.
private final class StatusItemDropView: NSView {
    var onFileDropped: ((URL) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractFileURL(from: sender) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = extractFileURL(from: sender) else { return false }
        onFileDropped?(url)
        return true
    }

    private func extractFileURL(from info: NSDraggingInfo) -> URL? {
        guard let items = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
            return nil
        }
        return items.first
    }
}

@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let appState: BinderAppState
    private let onCapture: () -> Void
    private let onOpenMainWindow: () -> Void
    private let onOpenReviewPanel: () -> Void
    private let onOpenSettings: () -> Void
    private let onFileDropped: (URL) -> Void

    private var quietModeMenuItem: NSMenuItem?
    private var reviewMenuItem: NSMenuItem?

    init(
        appState: BinderAppState,
        onCapture: @escaping () -> Void,
        onOpenMainWindow: @escaping () -> Void,
        onOpenReviewPanel: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onFileDropped: @escaping (URL) -> Void
    ) {
        self.appState = appState
        self.onCapture = onCapture
        self.onOpenMainWindow = onOpenMainWindow
        self.onOpenReviewPanel = onOpenReviewPanel
        self.onOpenSettings = onOpenSettings
        self.onFileDropped = onFileDropped
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        configureStatusItem()
    }

    func updateBadge(pendingCount: Int) {
        if let button = statusItem.button {
            button.title = pendingCount > 0 ? " \(pendingCount)" : ""
        }
        if let reviewItem = reviewMenuItem {
            reviewItem.isHidden = pendingCount == 0
            reviewItem.title = "Review Pending Proposals (\(pendingCount))"
        }
    }

    private func configureStatusItem() {
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "tray.full", accessibilityDescription: "Binder")
            button.image?.isTemplate = true

            let dropView = StatusItemDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onFileDropped = { [weak self] url in
                self?.onFileDropped(url)
            }
            button.addSubview(dropView)
        }

        let menu = NSMenu()
        let captureItem = NSMenuItem(title: "Capture Selection", action: #selector(handleCapture), keyEquivalent: "")
        captureItem.target = self
        menu.addItem(captureItem)

        let openItem = NSMenuItem(title: "Open Binder", action: #selector(handleOpenMain), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let reviewItem = NSMenuItem(title: "Review Pending Proposals", action: #selector(handleOpenReview), keyEquivalent: "")
        reviewItem.target = self
        reviewItem.isHidden = true
        self.reviewMenuItem = reviewItem
        menu.addItem(reviewItem)

        menu.addItem(.separator())

        let quietItem = NSMenuItem(title: "Quiet Mode", action: #selector(handleToggleQuiet), keyEquivalent: "")
        quietItem.target = self
        quietItem.state = appState.quietMode ? .on : .off
        self.quietModeMenuItem = quietItem
        menu.addItem(quietItem)

        let aboutItem = NSMenuItem(title: "About Binder", action: #selector(handleAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Binder", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func handleCapture() { onCapture() }
    @objc private func handleOpenMain() { onOpenMainWindow() }
    @objc private func handleOpenReview() { onOpenReviewPanel() }
    @objc private func handleAbout() { AboutBinder.show() }
    @objc private func handleOpenSettings() { onOpenSettings() }

    @objc private func handleToggleQuiet() {
        appState.toggleQuietMode()
        quietModeMenuItem?.state = appState.quietMode ? .on : .off
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
