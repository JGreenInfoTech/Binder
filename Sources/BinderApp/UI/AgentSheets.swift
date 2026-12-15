import AppKit
import BinderCore
import SwiftUI

struct InstructionSheet: View {
    let project: String
    let config: ProjectConfig
    @Environment(\.dismiss) private var dismiss
    @State private var filename = "AGENTS.md"
    @State private var status = ""

    private var markdown: String {
        AgentInstructions.markdown(project: project, config: config)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Agent Instructions").font(.title2.bold())
            Picker("File", selection: $filename) {
                ForEach(["AGENTS.md", "CLAUDE.md", "GEMINI.md"], id: \.self) { Text($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: filename) { _, _ in status = "" }
            Text("Use these instructions in your repository. If the file already exists, copy the block and merge it with your existing guidance.")
                .foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: markdown)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            Text(status).font(.caption).lineLimit(2)
            HStack {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Copy Instructions") {
                    NSPasteboard.general.clearContents()
                    status = NSPasteboard.general.setString(markdown, forType: .string)
                        ? "Copied instructions." : "Could not copy instructions."
                }
                Button("Create in Folder…") { create() }.buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 600, height: 470)
    }

    private func create() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Create " + filename
        if let repo = config.repo { panel.directoryURL = BinderUtilities.expandPath(repo) }
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let url = folder.appendingPathComponent(filename)
        do {
            try Data((markdown + "\n").utf8).write(to: url, options: .withoutOverwriting)
            status = "Created " + url.path
        } catch {
            status = FileManager.default.fileExists(atPath: url.path)
                ? "File already exists. Copy the block to merge it manually." : error.localizedDescription
        }
    }
}

struct ActivitySheet: View {
    let project: String?
    let log: AgentActivityLog
    @Environment(\.dismiss) private var dismiss
    @State private var events: [AgentActivity] = []
    @State private var enabled = true
    @State private var allProjects = false
    @State private var confirmClear = false
    @State private var errorText = ""

    private var visible: [AgentActivity] {
        guard let project, !allProjects else { return events }
        return events.filter { $0.project == project }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Agent Activity").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let project {
                Picker("Scope", selection: $allProjects) {
                    Text(project).tag(false)
                    Text("All projects & global calls").tag(true)
                }.pickerStyle(.segmented)
            }
            if !errorText.isEmpty {
                Text(errorText).foregroundStyle(.red)
            }
            List(visible) { event in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: event.tool).font(.body.monospaced().bold())
                        Text(verbatim: [event.client, event.project ?? "Global or unresolved", event.detail]
                            .compactMap { $0 }.joined(separator: " · "))
                            .foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(event.date.formatted(date: .abbreviated, time: .standard))
                        if event.failed {
                            Text("Tool error").foregroundStyle(.orange)
                        } else if let tokens = event.estimatedTokens {
                            Text("~\(tokens.formatted()) tokens").foregroundStyle(.secondary)
                        } else {
                            Text("Completed").foregroundStyle(.secondary)
                        }
                    }.font(.caption.monospacedDigit())
                }.padding(.vertical, 4)
            }
            .overlay {
                if visible.isEmpty {
                    ContentUnavailableView("No calls in this view", systemImage: "clock",
                        description: Text("Connect a local Binder MCP client and request a context pack."))
                }
            }
            Text("Latest 500 calls across projects. Client names are self-reported. Counts estimate returned text. Check Proposals for approval status.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Toggle("Record activity for all projects", isOn: Binding(
                    get: { enabled },
                    set: { value in
                        do { try log.setEnabled(value); refresh() }
                        catch { errorText = error.localizedDescription }
                    }
                ))
                Spacer()
                Button("Clear All…") { confirmClear = true }
                    .disabled(events.isEmpty)
                    .confirmationDialog("Clear activity for all projects?", isPresented: $confirmClear, titleVisibility: .visible) {
                        Button("Clear All Activity", role: .destructive) {
                            do { try log.clear(); refresh() }
                            catch { errorText = error.localizedDescription }
                        }
                    }
            }
        }
        .padding(20).frame(width: 640, height: 470)
        .task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func refresh() {
        do {
            let snapshot = try log.read()
            enabled = snapshot.enabled
            events = snapshot.events
            errorText = ""
        } catch { errorText = error.localizedDescription }
    }
}
