import AppKit
import BinderCore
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
    private let onJumpToSection: (String, String) -> Void

    private var quietModeMenuItem: NSMenuItem?
    private var reviewMenuItem: NSMenuItem?
    private var dueMenuItem: NSMenuItem?
    private var lastPendingCount: Int = 0

    init(
        appState: BinderAppState,
        onCapture: @escaping () -> Void,
        onOpenMainWindow: @escaping () -> Void,
        onOpenReviewPanel: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onFileDropped: @escaping (URL) -> Void,
        onJumpToSection: @escaping (String, String) -> Void
    ) {
        self.appState = appState
        self.onCapture = onCapture
        self.onOpenMainWindow = onOpenMainWindow
        self.onOpenReviewPanel = onOpenReviewPanel
        self.onOpenSettings = onOpenSettings
        self.onFileDropped = onFileDropped
        self.onJumpToSection = onJumpToSection
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        configureStatusItem()
        refreshStatus()
    }

    func updateBadge(pendingCount: Int) {
        self.lastPendingCount = pendingCount
        refreshStatus()
    }

    func refreshStatus() {
        let dueAlerts = appState.allAtOrPastDueItems
        let dueCount = dueAlerts.count
        let blockingCount = dueAlerts.filter { $0.item.isBlocking }.count

        if let button = statusItem.button {
            if dueCount > 0 {
                let tint: NSColor = blockingCount > 0 ? .systemRed : .systemOrange
                if let base = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Binder — Due items require attention"),
                   let colored = base.withSymbolConfiguration(.init(paletteColors: [tint])) {
                    colored.isTemplate = false
                    button.image = colored
                } else {
                    button.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Binder — Due items require attention")
                    button.image?.isTemplate = true
                }
                if lastPendingCount > 0 {
                    button.title = " \(dueCount) due · \(lastPendingCount)"
                } else {
                    button.title = " \(dueCount) due"
                }
                button.toolTip = blockingCount > 0
                    ? "Binder: \(dueCount) due/overdue item(s) (\(blockingCount) locking unrelated agent section writes)"
                    : "Binder: \(dueCount) due/overdue review item(s)"
            } else {
                let tray = NSImage(systemSymbolName: "tray.full", accessibilityDescription: "Binder")
                tray?.isTemplate = true
                button.image = tray
                button.title = lastPendingCount > 0 ? " \(lastPendingCount)" : ""
                button.toolTip = "Binder"
            }
        }

        if let reviewItem = reviewMenuItem {
            reviewItem.isHidden = lastPendingCount == 0
            reviewItem.title = "Review Pending Proposals (\(lastPendingCount))"
        }

        if let dueItem = dueMenuItem {
            if dueCount == 0 {
                dueItem.isHidden = true
                dueItem.submenu = nil
            } else {
                dueItem.isHidden = false
                let headerLabel = blockingCount > 0
                    ? "⚠️ Due / Overdue Deadlines (\(dueCount) · \(blockingCount) locking writes)"
                    : "⚠️ Due / Overdue Reviews (\(dueCount))"
                dueItem.title = headerLabel
                if let first = dueAlerts.first {
                    dueItem.representedObject = [first.project.slug, first.item.sectionSlug]
                }

                let sub = NSMenu()
                for entry in dueAlerts.prefix(12) {
                    let badge: String
                    if entry.item.isBlocking {
                        badge = entry.item.isOverdue ? "OVERDUE \(entry.item.dueDate)" : "DUE TODAY \(entry.item.dueDate)"
                    } else {
                        badge = entry.item.isOverdue ? "REVIEW OVERDUE \(entry.item.dueDate)" : "REVIEW TODAY \(entry.item.dueDate)"
                    }
                    let shortSummary = entry.item.summary.count > 64
                        ? String(entry.item.summary.prefix(63)) + "…"
                        : entry.item.summary
                    let child = NSMenuItem(
                        title: "[\(badge)] \(entry.project.name) › \(entry.item.sectionTitle): \(shortSummary)",
                        action: #selector(handleSelectDueItem(_:)),
                        keyEquivalent: ""
                    )
                    child.target = self
                    child.representedObject = [entry.project.slug, entry.item.sectionSlug]
                    sub.addItem(child)
                }
                if dueAlerts.count > 12 {
                    let more = NSMenuItem(
                        title: "Open Binder for +\(dueAlerts.count - 12) more…",
                        action: #selector(handleOpenMain),
                        keyEquivalent: ""
                    )
                    more.target = self
                    sub.addItem(.separator())
                    sub.addItem(more)
                }
                dueItem.submenu = sub
            }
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

        let dueItem = NSMenuItem(title: "Due / Overdue Deadlines", action: #selector(handleSelectDueItem(_:)), keyEquivalent: "")
        dueItem.target = self
        dueItem.isHidden = true
        self.dueMenuItem = dueItem
        menu.addItem(dueItem)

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

    @objc private func handleSelectDueItem(_ sender: NSMenuItem) {
        if let pair = sender.representedObject as? [String], pair.count == 2 {
            onJumpToSection(pair[0], pair[1])
        } else if let first = appState.allAtOrPastDueItems.first {
            onJumpToSection(first.project.slug, first.item.sectionSlug)
        } else {
            onOpenMainWindow()
        }
    }

    @objc private func handleToggleQuiet() {
        appState.toggleQuietMode()
        quietModeMenuItem?.state = appState.quietMode ? .on : .off
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
