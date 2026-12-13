import BinderCore
import SwiftUI

struct ProjectSettingsSheet: View {
    let appState: BinderAppState
    let projectSlug: String
    let originalConfig: ProjectConfig
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var description: String
    @State private var repo: String
    @State private var budgetText: String
    @State private var includeText: String
    @State private var allowPreciseTokens: Bool
    @State private var opPolicies: [String: PolicyLevel]

    private let editableOps = [
        ("add_clip", "Add clip"),
        ("file_clip", "File clip"),
        ("archive_clips", "Archive clips"),
        ("update_section", "Update section"),
        ("create_section", "Create section"),
        ("reorder_sections", "Reorder sections"),
        ("delete", "Delete")
    ]

    init(appState: BinderAppState, projectSlug: String, config: ProjectConfig) {
        self.appState = appState
        self.projectSlug = projectSlug
        self.originalConfig = config
        _name = State(initialValue: config.name)
        _description = State(initialValue: config.description)
        _repo = State(initialValue: config.repo ?? "")
        _budgetText = State(initialValue: String(config.contextPack.budget))
        _includeText = State(initialValue: config.contextPack.include.joined(separator: ", "))
        _allowPreciseTokens = State(initialValue: config.preciseTokenCounting ?? true)
        var ops: [String: PolicyLevel] = [:]
        for (key, _) in [
            ("add_clip", ""), ("file_clip", ""), ("archive_clips", ""),
            ("update_section", ""), ("create_section", ""), ("reorder_sections", ""), ("delete", "")
        ] {
            ops[key] = config.policies.policy(forOperation: key)
        }
        _opPolicies = State(initialValue: ops)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Project") {
                    TextField("Name", text: $name)
                    TextField("Description", text: $description)
                    TextField("Linked repo path (e.g. ~/code/acme-api)", text: $repo)
                        .font(BinderTheme.monoFont)
                    Toggle("Allow precise Anthropic token counting for this project", isOn: $allowPreciseTokens)
                }

                Section("Context Pack Recipe") {
                    TextField("Default budget (tokens)", text: $budgetText)
                        .font(BinderTheme.monoFont)
                    TextField("Include (comma-separated, e.g. overview, decisions(last 10))", text: $includeText)
                        .font(BinderTheme.monoFont)
                }

                Section("Agent Proposal Policies") {
                    ForEach(editableOps, id: \.0) { opKey, label in
                        Picker(label, selection: Binding(
                            get: { opPolicies[opKey] ?? .ask },
                            set: { opPolicies[opKey] = $0 }
                        )) {
                            Text("Apply").tag(PolicyLevel.apply)
                            Text("Ask").tag(PolicyLevel.ask)
                            Text("Always Ask").tag(PolicyLevel.alwaysAsk)
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    save()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(BinderTheme.spacingMD)
        }
        .frame(width: 520, height: 560)
    }

    private func save() {
        var next = originalConfig
        next.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        next.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        next.repo = cleanRepo.isEmpty ? nil : cleanRepo
        next.preciseTokenCounting = allowPreciseTokens ? nil : false

        if let budget = Int(budgetText.trimmingCharacters(in: .whitespacesAndNewlines)), budget >= 100 {
            next.contextPack.budget = budget
        }
        let includes = includeText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !includes.isEmpty {
            next.contextPack.include = includes
        }
        next.policies.operationRules = opPolicies

        appState.updateProjectConfig(slug: projectSlug, config: next)
    }
}
