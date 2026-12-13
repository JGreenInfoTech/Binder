import AppKit
import SwiftUI

/// Non-activating floating NSPanel that accepts keyboard input (so you can filter projects
/// and press Enter/Esc) without stealing application activation from the app you were in.
final class FloatingCapturePanel: NSPanel {
    var onEscape: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
final class CapturePanelController {
    private var panel: FloatingCapturePanel?
    private let appState: BinderAppState

    init(appState: BinderAppState) {
        self.appState = appState
    }

    func show(captured: CapturedInput? = nil, droppedFileURL: URL? = nil) {
        appState.refreshAll()
        close()

        let rect = NSRect(
            x: 0,
            y: 0,
            width: BinderTheme.capturePanelWidth,
            height: BinderTheme.capturePanelMinHeight
        )
        let panel = FloatingCapturePanel(contentRect: rect)
        panel.onEscape = { [weak self] in self?.close() }

        let view = CapturePanelView(
            appState: appState,
            initialCapture: captured,
            initialFileURL: droppedFileURL,
            onDismiss: { [weak self] in self?.close() }
        )

        let hosting = NSHostingView(rootView: view)
        let fitted = hosting.fittingSize
        let height = min(max(fitted.height, BinderTheme.capturePanelMinHeight), BinderTheme.capturePanelMaxHeight)
        panel.setContentSize(NSSize(width: BinderTheme.capturePanelWidth, height: height))
        panel.contentView = hosting

        positionPanelOnActiveScreen(panel)
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
    }

    private func positionPanelOnActiveScreen(_ panel: NSPanel) {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            panel.center()
            return
        }
        let width = BinderTheme.capturePanelWidth
        let height = panel.frame.height
        let x = visible.midX - width / 2
        let y = visible.maxY - height - 110
        panel.setFrameOrigin(NSPoint(x: x, y: max(visible.minY + 40, y)))
    }
}
