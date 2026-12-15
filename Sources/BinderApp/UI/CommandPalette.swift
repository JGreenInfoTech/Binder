import BinderCore
import SwiftUI

enum PaletteAction {
    case tab(WorkspaceTab)
    case project(String)
    case section(String, String)
    case clip(String, String)
    case about, newProject, newSection, settings, focus, context
}

struct CommandPalette: View {
    let state: BinderAppState
    let cancel: () -> Void
    let run: (PaletteAction) -> Void
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var index = 0
    @State private var completedTerm = ""
    @State private var hits: [SearchHit] = []
    @State private var message = ""

    private struct Entry {
        let title: String
        let detail: String
        let symbol: String
        let action: PaletteAction
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var entries: [Entry] {
        var rows = [Entry(title: "New Project", detail: "Create", symbol: "folder.badge.plus", action: .newProject)]
        if let project = state.selectedProjectSlug {
            rows = WorkspaceTab.allCases.map {
                Entry(title: $0.rawValue, detail: "Workspace", symbol: $0.symbol, action: .tab($0))
            } + rows
            rows.append(Entry(title: "Context Pack Inspector", detail: "Agent context and presets", symbol: "square.stack.3d.up", action: .context))
            rows.append(Entry(title: "New Section", detail: project, symbol: "doc.badge.plus", action: .newSection))
            rows.append(Entry(title: "Project Settings", detail: project, symbol: "gearshape", action: .settings))
            rows.append(Entry(title: "Focus Editor", detail: project, symbol: "pencil", action: .focus))
            for section in state.sections {
                rows.append(Entry(title: section.title, detail: section.slug + ".md", symbol: "doc.text",
                                  action: .section(project, section.slug)))
            }
        }
        rows.append(Entry(title: "About Binder", detail: "Version and build information", symbol: "info.circle", action: .about))
        for project in state.projects {
            rows.append(Entry(title: project.name, detail: project.slug, symbol: "books.vertical",
                              action: .project(project.slug)))
        }
        guard !term.isEmpty else { return rows }
        rows = rows.filter { ($0.title + " " + $0.detail).localizedStandardContains(term) }
        for hit in hits where completedTerm == term {
            let section = hit.kind == "section"
            rows.append(Entry(title: hit.title, detail: "\(hit.project) · \(hit.kind) · \(hit.snippet)",
                              symbol: section ? "doc.text.magnifyingglass" : "paperclip",
                              action: section ? .section(hit.project, hit.id) : .clip(hit.project, hit.id)))
        }
        func rank(_ item: Entry) -> Int {
            if item.title.localizedCaseInsensitiveCompare(term) == .orderedSame { return 0 }
            return item.title.localizedStandardContains(term) ? 1 : 2
        }
        return rows.sorted { rank($0) < rank($1) }
    }

    var body: some View {
        let results = entries
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Commands, projects and saved content", text: $query)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .onSubmit { if results.indices.contains(index) { run(results[index].action) } }
                    .onKeyPress(.downArrow) {
                        index = min(index + 1, max(0, results.count - 1))
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        index = max(0, index - 1)
                        return .handled
                    }
                Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(results.indices, id: \.self) { offset in
                            let entry = results[offset]
                            Button { run(entry.action) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: entry.symbol).frame(width: 20).foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.title).fontWeight(.medium).lineLimit(1)
                                        Text(entry.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    if offset == index { Image(systemName: "return").foregroundStyle(.secondary) }
                                }
                                .padding(9)
                                .background(Color.accentColor.opacity(offset == index ? 0.15 : 0), in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(offset)
                        }
                        if results.isEmpty && message.isEmpty { Text("No matches").padding() }
                    }
                    .padding(8)
                }
                .onChange(of: index) { _, value in proxy.scrollTo(value) }
                .onChange(of: query) { _, _ in
                    index = 0
                    hits = []
                    proxy.scrollTo(0)
                }
            }
            Divider()
            Text(message.isEmpty ? "↑ ↓  Select     ↩  Open     Esc  Close" : message)
                .font(.caption).foregroundStyle(.secondary).padding(10)
        }
        .frame(width: 560, height: 410)
        .onAppear { focused = true }
        .task(id: query) {
            let needle = term
            guard !needle.isEmpty else { message = ""; return }
            message = "Searching all projects…"
            let store = state.store
            do {
                try await Task.sleep(for: .milliseconds(220))
                let found = try await Task.detached(priority: .userInitiated) {
                    try store.search(query: needle, limit: 40)
                }.value
                guard !Task.isCancelled else { return }
                completedTerm = needle
                hits = found
                message = ""
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
