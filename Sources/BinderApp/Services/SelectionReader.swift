import AppKit
import ApplicationServices
import Foundation

public struct CapturedInput: Sendable, Equatable {
    public var text: String
    public var fileURL: URL?
    public var imageData: Data?
    public var sourceApp: String?
    public var sourceTitle: String?
    public var fromClipboardFallback: Bool
    public var secretWarning: String?

    public init(
        text: String = "",
        fileURL: URL? = nil,
        imageData: Data? = nil,
        sourceApp: String? = nil,
        sourceTitle: String? = nil,
        fromClipboardFallback: Bool = false,
        secretWarning: String? = nil
    ) {
        self.text = text
        self.fileURL = fileURL
        self.imageData = imageData
        self.sourceApp = sourceApp
        self.sourceTitle = sourceTitle
        self.fromClipboardFallback = fromClipboardFallback
        self.secretWarning = secretWarning
    }
}

enum SecretDetector {
    private static let patterns: [(label: String, regex: String)] = [
        ("Anthropic API key", #"sk-ant-[A-Za-z0-9\-_]{20,}"#),
        ("OpenAI-style secret key", #"\bsk-[A-Za-z0-9]{20,}\b"#),
        ("GitHub personal access token", #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}\b"#),
        ("GitHub fine-grained token", #"\bgithub_pat_[A-Za-z0-9_]{30,}\b"#),
        ("AWS access key ID", #"\bAKIA[0-9A-Z]{16}\b"#),
        ("Private key block", #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
        ("Bearer token", #"Bearer\s+[A-Za-z0-9\-_\.=]{24,}"#)
    ]

    static func detect(in text: String) -> String? {
        for (label, pattern) in patterns {
            if text.range(of: pattern, options: .regularExpression) != nil {
                return "Looks like this selection contains a \(label)."
            }
        }
        return nil
    }
}

enum AccessibilityHelper {
    static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func requestPermissionPrompt() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: kCFBooleanTrue as Any] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}

/// Reads the current selection from the frontmost app using:
/// 1. macOS Accessibility API (`kAXSelectedTextAttribute`)
/// 2. Clipboard snapshot + synthetic ⌘C + clipboard restore
/// 3. Fallback to whatever is currently on the clipboard
@MainActor
enum SelectionReader {
    static func captureCurrentSelection() async -> CapturedInput {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName
        let windowTitle = readFocusedWindowTitle(pid: frontApp?.processIdentifier)

        // 1. Try Accessibility API directly.
        if AccessibilityHelper.isTrusted, let axText = readSelectedTextViaAX(), !axText.isEmpty {
            return CapturedInput(
                text: axText,
                sourceApp: appName,
                sourceTitle: windowTitle,
                fromClipboardFallback: false,
                secretWarning: SecretDetector.detect(in: axText)
            )
        }

        // 2. Fallback: save clipboard, send ⌘C, read, restore clipboard.
        if AccessibilityHelper.isTrusted, let copied = await readSelectedTextViaCommandC(), !copied.isEmpty {
            return CapturedInput(
                text: copied,
                sourceApp: appName,
                sourceTitle: windowTitle,
                fromClipboardFallback: false,
                secretWarning: SecretDetector.detect(in: copied)
            )
        }

        // 3. Final fallback: offer current clipboard contents (file URL, image, or text).
        let pb = NSPasteboard.general
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let firstFile = fileURLs.first {
            return CapturedInput(
                fileURL: firstFile,
                sourceApp: appName,
                sourceTitle: firstFile.lastPathComponent,
                fromClipboardFallback: true
            )
        }
        if let pngData = readClipboardImagePNG(from: pb) {
            return CapturedInput(
                imageData: pngData,
                sourceApp: appName,
                sourceTitle: windowTitle ?? "Clipboard Image",
                fromClipboardFallback: true
            )
        }
        let clipText = pb.string(forType: .string) ?? ""
        return CapturedInput(
            text: clipText,
            sourceApp: appName,
            sourceTitle: windowTitle,
            fromClipboardFallback: true,
            secretWarning: SecretDetector.detect(in: clipText)
        )
    }

    private static func readClipboardImagePNG(from pb: NSPasteboard) -> Data? {
        if let png = pb.data(forType: .png) {
            return png
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        return nil
    }

    private static func readSelectedTextViaAX() -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedElement = focusedRef else {
            return nil
        }

        var selectedRef: CFTypeRef?
        let element = focusedElement as! AXUIElement
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedRef) == .success,
              let selected = selectedRef as? String else {
            return nil
        }
        return selected
    }

    private static func readFocusedWindowTitle(pid: pid_t?) -> String? {
        guard AccessibilityHelper.isTrusted, let pid else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let window = windowRef else {
            return nil
        }
        var titleRef: CFTypeRef?
        let winElement = window as! AXUIElement
        guard AXUIElementCopyAttributeValue(winElement, kAXTitleAttribute as CFString, &titleRef) == .success,
              let title = titleRef as? String, !title.isEmpty else {
            return nil
        }
        return title
    }

    private static func readSelectedTextViaCommandC() async -> String? {
        let pb = NSPasteboard.general
        let savedItems = snapshotPasteboard(pb)
        let initialChangeCount = pb.changeCount

        // Send synthetic ⌘C (keyCode 8 = 'c')
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false) else {
            return nil
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)

        // Wait up to ~360ms for slower apps (Electron, browsers) to populate the pasteboard.
        var copied: String?
        var pasteboardChanged = false
        for _ in 0..<24 {
            try? await Task.sleep(for: .milliseconds(15))
            if pb.changeCount != initialChangeCount {
                pasteboardChanged = true
                copied = pb.string(forType: .string)
                break
            }
        }

        // Only restore the pasteboard if ⌘C actually changed it, so lazily provided types aren't dropped.
        if pasteboardChanged {
            restorePasteboard(pb, items: savedItems)
        }
        return copied
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pb.pasteboardItems else { return [] }
        return items.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
    }

    private static func restorePasteboard(_ pb: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        guard !items.isEmpty else { return }
        let restored: [NSPasteboardItem] = items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pb.writeObjects(restored)
    }
}
