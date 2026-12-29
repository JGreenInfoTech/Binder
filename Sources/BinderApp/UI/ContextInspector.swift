import AppKit
import BinderCore
import SwiftUI

struct ContextInspector: View {
    let state: BinderAppState
    let project: String
    @State private var config: ProjectConfig

    init(state: BinderAppState, project: String, config: ProjectConfig) {
        self.state = state
        self.project = project
        _config = State(initialValue: config)
    }

    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable {
        let id = UUID()
        var definition: SectionDefinition
        var enabled: Bool
        var recent: Int
        var heading: String?
        var slug: String { definition.slug }
        var spec: String {
            let cleanHeading = heading?.trimmingCharacters(in: .whitespacesAndNewlines)
            let activeHeading = (cleanHeading?.isEmpty ?? true) ? nil : cleanHeading
            return ContextPackInclude(
                slug: slug,
                lastCount: (activeHeading == nil && recent > 0) ? recent : nil,
                heading: activeHeading
            ).rawSpec
        }
    }

    @State private var rows: [Row] = []
    @State private var budget = "8000"
    @State private var name = ""
    @State private var guidance = ""
    @State private var showInstructions = false
    @State private var showActivity = false
    @State private var pack: ContextPack?
    @State private var message = ""
    @State private var failure = ""
    @State private var confirmDelete = false
    @State private var revision = 0

    private var key: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var recipe: ContextPackRecipe {
        let hint = guidance.trimmingCharacters(in: .whitespacesAndNewlines)
        return ContextPackRecipe(budget: Int(budget) ?? 0, include: rows.filter(\.enabled).map(\.spec),
                                 whenToUse: hint.isEmpty ? nil : hint)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Context Pack", systemImage: "square.stack.3d.up").font(.title2.bold())
                Text(config.name).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Agent Activity") { showActivity = true }
                Button("Instructions…") { showInstructions = true }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            HStack(spacing: 0) {
                controls.frame(width: 320)
                Divider()
                preview
            }
            Divider()
            HStack {
                Text(message.isEmpty ? "Preview uses saved sections. Unsaved edits are excluded." : message)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button("Export Markdown…") { exportMarkdown() }.disabled(pack == nil)
                Button("Copy Context") {
                    guard let pack else { return }
                    NSPasteboard.general.clearContents()
                    message = NSPasteboard.general.setString(pack.markdown, forType: .string)
                        ? "Copied the preview to the clipboard." : "Could not copy context."
                }
                .buttonStyle(.borderedProminent)
                .disabled(pack == nil)
            }.padding()
        }
        .frame(width: 810, height: 540)
        .sheet(isPresented: $showInstructions) {
            InstructionSheet(project: project, config: config)
        }
        .sheet(isPresented: $showActivity) {
            ActivitySheet(project: project, log: AgentActivityLog(store: state.store))
        }
        .onAppear { load(config.contextPack, named: "") }
        .onChange(of: recipe) { _, _ in
            pack = nil
            message = ""
            revision += 1
        }
        .task(id: revision) { await rebuild() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu("Load recipe") {
                    Button("Project Default") { load(config.contextPack, named: "") }
                    ForEach(config.contextPresets.keys.sorted(), id: \.self) { preset in
                        Button(preset) {
                            if let value = config.contextPresets[preset] { load(value, named: preset) }
                        }
                    }
                }
                Button("Set Default") { save(defaultRecipe: true) }
                    .disabled(pack == nil || recipe == config.contextPack)
            }
            HStack {
                TextField("Preset name", text: $name)
                Button(config.contextPresets[key] == nil ? "Save" : "Update") { save() }
                    .disabled(key.isEmpty || pack == nil)
                Button { confirmDelete = true } label: {
                    Label("Delete preset", systemImage: "trash").labelStyle(.iconOnly)
                }
                .disabled(config.contextPresets[key] == nil)
                .confirmationDialog("Delete preset “\(key)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) { save(remove: true) }
                }
            }
            TextField("When to use (optional)", text: $guidance, axis: .vertical)
                .lineLimit(1...2)
                .help("Tell agents which tasks this recipe suits. They see this in list_projects.")
            Divider()
            HStack {
                Text("Token budget").fontWeight(.medium)
                Spacer()
                TextField("Tokens", text: $budget).frame(width: 84).multilineTextAlignment(.trailing)
            }
            Text("Drag to prioritize. Higher sections get space first. Log limits use the newest entries.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List {
                ForEach($rows) { $row in
                    ContextRow(row: $row, entry: pack?.manifest.first { $0.slug == row.slug })
                }
                .onMove { source, destination in rows.move(fromOffsets: source, toOffset: destination) }
            }
            .listStyle(.inset)
            Text("Set Default changes what agents receive when they omit the preset. Named presets are opt-in.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
    }

    private struct ContextRow: View {
        @Binding var row: Row
        let entry: ContextPackManifestEntry?

        var body: some View {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                    Toggle(row.definition.title, isOn: $row.enabled).toggleStyle(.checkbox).lineLimit(1)
                    Spacer()
                    if let entry {
                        Text("~\(entry.includedTokens)/\(entry.totalTokens)").font(.caption.monospacedDigit())
                    }
                }
                if let currentHeading = row.heading {
                    HStack(spacing: 4) {
                        Text("#")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        TextField(
                            "Subheading filter",
                            text: Binding(
                                get: { row.heading ?? currentHeading },
                                set: { row.heading = $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.caption)
                        Button {
                            row.heading = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Include full section instead of a single #heading")
                    }
                    .padding(.leading, 22)
                }
                HStack {
                    if let entry {
                        Text(row.enabled ? entry.status.rawValue.capitalized : "Excluded")
                            .foregroundStyle(row.enabled && entry.status != .included ? Color.orange : Color.secondary)
                    }
                    if row.enabled && row.definition.effectiveStyle == .log && row.heading == nil {
                        Spacer()
                        Stepper(row.recent == 0 ? "All entries" : "Last \(row.recent)", value: $row.recent, in: 0...max(1000, row.recent))
                            .fixedSize()
                    } else if row.enabled && row.definition.effectiveStyle == .prose && row.heading == nil {
                        Spacer()
                        Button("# Heading…") {
                            row.heading = ""
                        }
                        .buttonStyle(.link)
                    }
                }.font(.caption).padding(.leading, 22)
            }.padding(.vertical, 4)
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Agent Markdown").font(.headline)
                Spacer()
                Button { revision += 1 } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .help("Reload saved content")
            }
            if let pack {
                ProgressView(value: Double(pack.usedTokens), total: Double(pack.budgetTokens))
                Text("~\(pack.usedTokens.formatted()) of \(pack.budgetTokens.formatted()) tokens • estimated")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Divider()
                ScrollView {
                    Text(verbatim: pack.markdown).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if !failure.isEmpty {
                Text(failure).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
            Spacer(minLength: 0)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func load(_ value: ContextPackRecipe, named preset: String) {
        guidance = value.whenToUse ?? ""
        name = preset
        budget = String(value.budget)
        var ordered: [Row] = []
        var includedSlugs = Set<String>()
        let expandedIncludes = ContextPackBuilder.expandIncludeSpecs(value.parsedIncludes, sections: config.sections)
        for item in expandedIncludes {
            guard let def = config.sections.first(where: { $0.slug == item.slug }) else { continue }
            includedSlugs.insert(item.slug)
            ordered.append(Row(definition: def, enabled: true, recent: item.lastCount ?? 0, heading: item.heading))
        }
        for def in config.sections where includedSlugs.insert(def.slug).inserted {
            ordered.append(Row(definition: def, enabled: false, recent: 0, heading: nil))
        }
        rows = ordered
        revision += 1
    }

    private func rebuild() async {
        let value = recipe
        pack = nil
        failure = ""
        guard value.budget >= 100 else { failure = "Enter a budget of at least 100 tokens."; return }
        let store = state.store
        let slug = project
        do {
            try await Task.sleep(for: .milliseconds(120))
            let result = try await Task.detached(priority: .userInitiated) {
                try store.buildContextPack(project: slug, budgetOverride: value.budget, includeOverride: value.include)
            }.value
            guard !Task.isCancelled, value == recipe else { return }
            pack = result
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func save(defaultRecipe: Bool = false, remove: Bool = false) {
        do {
            var next = try state.store.loadProjectConfig(slug: project)
            guard next == config else {
                state.refreshAll()
                message = "Project settings changed. Reopen the inspector to reload."
                return
            }
            if defaultRecipe { next.contextPack = recipe }
            else if remove { next.contextPresets.removeValue(forKey: key) }
            else { next.contextPresets[key] = recipe }
            let path = try state.store.saveProjectConfig(next, slug: project)
            config = next
            defer { state.refreshAll() }
            do {
                _ = try state.git.commit(paths: [path], actor: "user", reason: "Update context recipes for \(project)")
                state.externalEditWatcher.refreshBaseline()
                message = defaultRecipe ? "Saved the agent default." : (remove ? "Preset removed." : "Preset saved for agents.")
            } catch {
                message = "Saved locally, but Git failed. " + error.localizedDescription
            }
        } catch { message = error.localizedDescription }
    }

    private func exportMarkdown() {
        guard let pack else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = project + "-context.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try pack.markdown.write(to: url, atomically: true, encoding: .utf8)
            message = "Exported \(url.lastPathComponent)."
        } catch { message = error.localizedDescription }
    }
}
