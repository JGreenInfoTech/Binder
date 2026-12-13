import AppKit
import SwiftUI

struct SettingsView: View {
    let appState: BinderAppState
    @State private var axTrusted: Bool = AccessibilityHelper.isTrusted
    @State private var captureCombo: HotKeyCombo
    @State private var openBinderCombo: HotKeyCombo
    @State private var cliInstallStatus: String?

    init(appState: BinderAppState) {
        self.appState = appState
        _captureCombo = State(initialValue: appState.hotKeyManager.combo(for: .captureSelection))
        _openBinderCombo = State(initialValue: appState.hotKeyManager.combo(for: .openBinder))
    }

    var body: some View {
        Form {
            Section("Shortcuts & Capture") {
                HStack {
                    Text("Capture Selection")
                    Spacer()
                    HotKeyRecorderButton(combo: $captureCombo) { updated in
                        appState.hotKeyManager.update(combo: updated, for: .captureSelection)
                    }
                }

                HStack {
                    Text("Open Binder")
                    Spacer()
                    HotKeyRecorderButton(combo: $openBinderCombo) { updated in
                        appState.hotKeyManager.update(combo: updated, for: .openBinder)
                    }
                }

                Toggle("Show \"File straight to\" in capture panel", isOn: Binding(
                    get: { appState.alwaysShowSectionPicker },
                    set: { appState.alwaysShowSectionPicker = $0 }
                ))

                Toggle("Show Binder icon in Dock", isOn: Binding(
                    get: { appState.showInDock },
                    set: { appState.showInDock = $0 }
                ))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Accessibility Permission")
                            .font(BinderTheme.bodyFont)
                        Text("Needed to read selected text from other apps.")
                            .font(BinderTheme.captionFont)
                            .foregroundStyle(BinderTheme.textSecondary)
                    }
                    Spacer()
                    if axTrusted {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(BinderTheme.captionFont)
                    } else {
                        Button("Grant Access…") {
                            AccessibilityHelper.requestPermissionPrompt()
                            Task {
                                try? await Task.sleep(for: .seconds(1))
                                axTrusted = AccessibilityHelper.isTrusted
                            }
                        }
                    }
                }
            }

            Section("Storage & Agents") {
                HStack {
                    Text("Binder Root")
                    Spacer()
                    Text(appState.store.rootURL.path)
                        .font(BinderTheme.monoFont)
                        .foregroundStyle(BinderTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Reveal") {
                        NSWorkspace.shared.activateFileViewerSelecting([appState.store.rootURL])
                    }
                    .controlSize(.small)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Command-Line MCP Helper")
                            .font(BinderTheme.bodyFont)
                        Text(cliInstallStatus ?? "Links ~/.local/bin/binder-mcp for Claude Code and Antigravity.")
                            .font(BinderTheme.captionFont)
                            .foregroundStyle(BinderTheme.textSecondary)
                    }
                    Spacer()
                    Button("Install Helper") {
                        installCLIHelper()
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 390)
        .onAppear {
            axTrusted = AccessibilityHelper.isTrusted
        }
    }

    private func installCLIHelper() {
        guard let helperURL = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("binder-mcp"),
              FileManager.default.fileExists(atPath: helperURL.path) else {
            cliInstallStatus = "binder-mcp not found inside app bundle."
            return
        }
        let binDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
        let dest = binDir.appendingPathComponent("binder-mcp")
        do {
            try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.createSymbolicLink(at: dest, withDestinationURL: helperURL)
            cliInstallStatus = "Linked to ~/.local/bin/binder-mcp"
        } catch {
            cliInstallStatus = "Failed: \(error.localizedDescription)"
        }
    }
}
