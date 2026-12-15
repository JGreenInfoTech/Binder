import AppKit
import BinderCore
import SwiftUI

struct SettingsView: View {
    let appState: BinderAppState
    @State private var axTrusted: Bool = AccessibilityHelper.isTrusted
    @State private var captureCombo: HotKeyCombo
    @State private var openBinderCombo: HotKeyCombo
    @State private var showActivity = false
    @State private var cliInstallStatus: String?
    @State private var apiKeyInput: String = ""
    @State private var hasStoredAPIKey: Bool = false
    @State private var apiKeyStatus: String?

    init(appState: BinderAppState) {
        self.appState = appState
        _captureCombo = State(initialValue: appState.hotKeyManager.combo(for: .captureSelection))
        _openBinderCombo = State(initialValue: appState.hotKeyManager.combo(for: .openBinder))
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Binder " + BinderBuild.current.label)
                        .font(.callout)
                        .textSelection(.enabled)
                    Spacer()
                    Button("About Binder") { AboutBinder.show() }
                }
            }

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

            Section("Token Counting (Optional)") {
                Toggle("Precise counting via Anthropic API", isOn: Binding(
                    get: { appState.preciseTokenCountingEnabled },
                    set: { appState.preciseTokenCountingEnabled = $0 }
                ))

                TextField("Model ID", text: Binding(
                    get: { appState.preciseTokenModel },
                    set: { appState.preciseTokenModel = $0 }
                ))
                .font(BinderTheme.monoFont)

                HStack {
                    SecureField(hasStoredAPIKey ? "API key stored in Keychain (enter to replace)" : "Anthropic API key…", text: $apiKeyInput)
                    Button("Save") {
                        do {
                            try KeychainHelper.saveAnthropicAPIKey(apiKeyInput)
                            hasStoredAPIKey = KeychainHelper.loadAnthropicAPIKey() != nil
                            apiKeyInput = ""
                            apiKeyStatus = "Saved to macOS Keychain."
                        } catch {
                            apiKeyStatus = error.localizedDescription
                        }
                    }
                    .controlSize(.small)
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasStoredAPIKey {
                        Button("Clear") {
                            KeychainHelper.deleteAnthropicAPIKey()
                            hasStoredAPIKey = false
                            apiKeyStatus = "Removed from Keychain."
                        }
                        .controlSize(.small)
                    }
                }

                Text(apiKeyStatus ?? "Off by default. When enabled, clip text is sent to Anthropic's free count_tokens endpoint and cached in index.sqlite. Can be disabled per project.")
                    .font(BinderTheme.captionFont)
                    .foregroundStyle(BinderTheme.textSecondary)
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

                Button("Agent Activity & Privacy…") { showActivity = true }

                let activeGrants = appState.proposalWatcher.activeTrustGrants
                if !activeGrants.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Active 1-Hour Approvals (\(activeGrants.count))")
                                .font(BinderTheme.bodyFont.weight(.medium))
                            Spacer()
                            Button("Revoke All") {
                                appState.proposalWatcher.revokeAllTrust()
                            }
                            .controlSize(.small)
                        }
                        ForEach(activeGrants) { grant in
                            HStack {
                                Text("\(grant.agent) · \(grant.opName) in \(grant.project) (\(max(1, grant.remainingSeconds() / 60))m left)")
                                    .font(BinderTheme.captionFont)
                                    .foregroundStyle(BinderTheme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button("Revoke") {
                                    appState.proposalWatcher.revokeTrust(id: grant.id)
                                }
                                .controlSize(.mini)
                            }
                        }
                    }
                    .padding(.vertical, 2)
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
        .sheet(isPresented: $showActivity) {
            ActivitySheet(project: nil, log: AgentActivityLog(store: appState.store))
        }
        .frame(width: 500, height: 500)
        .onAppear {
            axTrusted = AccessibilityHelper.isTrusted
            hasStoredAPIKey = KeychainHelper.loadAnthropicAPIKey() != nil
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
            // Always attempt removal first so broken symlinks (where fileExists returns false) are replaced cleanly.
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.createSymbolicLink(at: dest, withDestinationURL: helperURL)
            cliInstallStatus = "Linked to ~/.local/bin/binder-mcp"
        } catch {
            cliInstallStatus = "Failed: \(error.localizedDescription)"
        }
    }
}
