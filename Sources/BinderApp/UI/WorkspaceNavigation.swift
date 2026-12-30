import BinderCore
import SwiftUI

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case inbox = "Inbox"
    case sections = "Sections"
    case files = "Files"
    case proposals = "Proposals"
    case history = "History"

    var id: String { rawValue }

    var shortcut: KeyEquivalent {
        switch self {
        case .inbox: "1"
        case .sections: "2"
        case .files: "3"
        case .proposals: "4"
        case .history: "5"
        }
    }

    var symbol: String {
        switch self {
        case .inbox: "tray"
        case .sections: "doc.text"
        case .files: "folder"
        case .proposals: "checklist"
        case .history: "clock.arrow.circlepath"
        }
    }
}

struct WorkspaceFilter: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .accessibilityLabel(Text(prompt))
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
    }
}

struct WorkspaceSidebar: View {
    let state: BinderAppState
    @Binding var tab: WorkspaceTab
    let select: (String) -> Void
    let settings: (String) -> Void
    let delete: (ProjectSummary) -> Void
    let createProject: () -> Void
    @State private var query = ""

    private var projects: [ProjectSummary] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? state.projects : state.projects.filter {
            $0.name.localizedStandardContains(term) || $0.slug.localizedStandardContains(term)
        }
    }

    private func count(_ item: WorkspaceTab) -> Int {
        switch item {
        case .inbox: state.inboxClips.count
        case .sections: state.sections.count
        case .files: state.projectFiles.count
        case .history: 0
        case .proposals:
            state.proposalWatcher.allRecords.filter {
                $0.request.project == state.selectedProjectSlug && ($0.status == .pending || $0.status == .deferred)
            }.count
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if state.selectedProjectSlug != nil {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Workspace").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.leading, 8).padding(.bottom, 4)
                    ForEach(WorkspaceTab.allCases) { item in
                        destination(item)
                    }
                }
                .padding(10)
                Divider()
            }
            WorkspaceFilter(prompt: "Filter projects", text: $query)
                .padding(12)
            projectList
            Divider()
            Button(action: createProject) {
                Label("New Project", systemImage: "plus.circle")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .padding(14)
        }
        .background(.regularMaterial)
    }

    private func destination(_ item: WorkspaceTab) -> some View {
        let selected = tab == item
        let number = count(item)
        return Button { tab = item } label: {
            HStack(spacing: 9) {
                Image(systemName: item.symbol)
                    .frame(width: 18)
                    .foregroundStyle(Color.accentColor)
                Text(item.rawValue).fontWeight(selected ? .semibold : .regular)
                Spacer()
                if number > 0 {
                    Text(number.formatted())
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(Color.accentColor.opacity(selected ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var projectList: some View {
        List(selection: Binding<String?>(
            get: { state.selectedProjectSlug },
            set: { slug in
                guard let slug, slug != state.selectedProjectSlug else { return }
                select(slug)
            }
        )) {
            Section("Projects") {
                ForEach(projects, id: \.slug) { project in
                    let urgentCount = project.atOrPastDueItems.count
                    let hasBlocking = !project.blockingDueItems.isEmpty
                    HStack(spacing: 8) {
                        Image(systemName: urgentCount > 0 ? "exclamationmark.triangle.fill" : "books.vertical")
                            .foregroundStyle(urgentCount > 0 ? (hasBlocking ? BinderTheme.dangerText : BinderTheme.warningText) : .secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(project.name).lineLimit(1).fontWeight(.medium)
                            Text("~\(project.totalTokens.formatted()) tokens")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if urgentCount > 0 {
                            Text("\(urgentCount) due")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(hasBlocking ? BinderTheme.dangerText : BinderTheme.warningText)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    (hasBlocking ? BinderTheme.dangerBackground : BinderTheme.warningBackground),
                                    in: Capsule()
                                )
                                .help(hasBlocking
                                    ? "\(urgentCount) item(s) at or past due date (locking unrelated section writes)"
                                    : "\(urgentCount) review item(s) at or past due date")
                        }
                        if project.inboxCount > 0 {
                            Text(project.inboxCount.formatted()).font(.caption.monospacedDigit())
                                .help("Clips in inbox")
                        }
                    }
                    .padding(.vertical, 4)
                    .tag(project.slug)
                    .help(project.name)
                    .contextMenu {
                        Button("Project Settings…") { settings(project.slug) }
                        Divider()
                        Button("Delete Project…", role: .destructive) { delete(project) }
                    }
                }
                if projects.isEmpty {
                    Text(query.isEmpty ? "No projects yet" : "No matching projects")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }
}
