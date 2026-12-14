import AppKit
import BinderCore
import SwiftUI

struct MainWindowView: View {
    let appState: BinderAppState

    @State private var showSidebar: Bool = true
    @State private var activeTab: WorkspaceTab = .inbox
    @State private var selectedSectionSlug: String?
    @State private var draftFile: DraftFile?
    @State private var draftWrite: Task<Void, Never>?
    @State private var recoveredDraft = false
    @State private var draftMarkdown: String = ""
    @State private var lastLoadedContent: String = ""
    @State private var lastLoadedVersion: String?
    @State private var hasExternalDiskConflict: Bool = false
    private enum Destination {
        case section(String)
        case project(String, settings: Bool)
        case newProject
    }

    @State private var pendingDestination: Destination?
    @State private var showPreview: Bool = false
    @State private var showNewProjectSheet: Bool = false
    @State private var showProjectSettingsSheet: Bool = false
    @State private var showNewSectionSheet: Bool = false
    @State private var sectionToRename: SectionContent?
    @State private var sectionToDelete: SectionContent?
    @State private var projectToDelete: ProjectSummary?
    @State private var commitToRevert: GitCommit?
    @State private var commitToRevertFiles: [String] = []
    @State private var hoveredSectionSlug: String?

    private var isDraftDirty: Bool {
        draftMarkdown != lastLoadedContent
    }

    private enum WorkspaceTab: String, CaseIterable, Identifiable {
        case inbox = "Inbox"
        case sections = "Sections"
        case files = "Files"
        case proposals = "Proposals"
        case history = "History"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            topChromeBar
            if let err = appState.lastError {
                errorBanner(err)
            }
            Divider()
            HStack(spacing: 0) {
                if showSidebar {
                    sidebar
                        .frame(width: 220)
                    Divider()
                }
                detailArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: BinderTheme.mainWindowMinWidth, minHeight: BinderTheme.mainWindowMinHeight)
        .sheet(isPresented: $showNewProjectSheet) {
            NewProjectSheet(appState: appState)
        }
        .sheet(isPresented: $showProjectSettingsSheet) {
            if let slug = appState.selectedProjectSlug, let config = appState.selectedProjectConfig {
                ProjectSettingsSheet(appState: appState, projectSlug: slug, config: config)
            }
        }
        .sheet(isPresented: $showNewSectionSheet) {
            if let slug = appState.selectedProjectSlug {
                NewSectionSheet(appState: appState, projectSlug: slug)
            }
        }
        .sheet(item: $sectionToRename) { section in
            if let slug = appState.selectedProjectSlug {
                RenameSectionSheet(appState: appState, projectSlug: slug, section: section)
            }
        }
        .alert(
            "Delete Section?",
            isPresented: Binding(
                get: { sectionToDelete != nil },
                set: { if !$0 { sectionToDelete = nil } }
            ),
            presenting: sectionToDelete
        ) { sec in
            Button("Delete", role: .destructive) {
                if let slug = appState.selectedProjectSlug {
                    appState.deleteSection(project: slug, section: sec.slug, baseVersion: sec.baseVersion)
                }
                sectionToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                sectionToDelete = nil
            }
        } message: { sec in
            Text("Remove \"\(sec.title)\" and its markdown file? You can still recover it from History.")
        }
        .alert(
            "Delete Project?",
            isPresented: Binding(
                get: { projectToDelete != nil },
                set: { if !$0 { projectToDelete = nil } }
            ),
            presenting: projectToDelete
        ) { project in
            Button("Delete", role: .destructive) {
                appState.deleteProject(slug: project.slug)
                projectToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                projectToDelete = nil
            }
        } message: { project in
            Text("Delete project \"\(project.name)\" and its folder from ~/Binder/? The removal is committed to git so it can still be recovered via git history.")
        }
        .alert(
            "Revert Commit?",
            isPresented: Binding(
                get: { commitToRevert != nil },
                set: { if !$0 { commitToRevert = nil } }
            ),
            presenting: commitToRevert
        ) { commit in
            Button("Revert", role: .destructive) {
                appState.revertCommit(commit)
                commitToRevert = nil
            }
            Button("Cancel", role: .cancel) {
                commitToRevert = nil
            }
        } message: { commit in
            let fileSummary = commitToRevertFiles.isEmpty
                ? "This adds a new commit undoing \(commit.shortHash)."
                : "Files touched:\n\(commitToRevertFiles.prefix(8).joined(separator: "\n"))"
            Text("\(commit.subject)\n\n\(fileSummary)")
        }
        .alert(
            "Unsaved Changes",
            isPresented: Binding(
                get: { pendingDestination != nil },
                set: { if !$0 { pendingDestination = nil } }
            ),
            presenting: pendingDestination
        ) { destination in
            Button("Save") {
                if saveDraft() { navigate(to: destination) }
            }
            Button("Discard Changes", role: .destructive) {
                clearDraft()
                syncSelectedSection(force: true)
                navigate(to: destination)
            }
            Button("Keep Editing", role: .cancel) {}
        } message: { _ in
            Text("Save your edits before leaving this section?")
        }
        .onAppear {
            appState.refreshAll()
            syncSelectedSection(force: draftFile == nil)
        }
        .onDisappear { flushDraft() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            flushDraft()
        }
        .onChange(of: appState.selectedProjectSlug) { _, _ in
            syncSelectedSection(force: true)
        }
        .onChange(of: appState.sections) { _, _ in
            syncSelectedSection(force: false)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: BinderTheme.spacingSM) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(BinderTheme.warningText)
            Text(message)
                .font(BinderTheme.captionFont)
                .foregroundStyle(BinderTheme.textPrimary)
                .lineLimit(2)
            Spacer()
            Button("Dismiss") {
                appState.clearError()
            }
            .buttonStyle(.borderless)
            .font(BinderTheme.captionFont.weight(.semibold))
        }
        .padding(.horizontal, BinderTheme.spacingMD)
        .padding(.vertical, 6)
        .background(BinderTheme.warningBackground)
    }

    /// Fixed top bar so the sidebar toggle button stays pinned in the top-left and never jumps.
    private var topChromeBar: some View {
        HStack(spacing: BinderTheme.spacingSM) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showSidebar.toggle()
                }
            } label: {
                Image(systemName: "sidebar.left")
            }
            .buttonStyle(.borderless)
            .help("Toggle Sidebar")

            Button {
                requestNavigation(.newProject)
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("New Project")

            Divider()
                .frame(height: 16)
                .padding(.horizontal, 4)

            if let config = appState.selectedProjectConfig {
                Text(config.name)
                    .font(BinderTheme.titleFont)
                Button {
                    showProjectSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(BinderTheme.captionFont)
                        .foregroundStyle(BinderTheme.textSecondary)
                }
                .buttonStyle(.borderless)
                .help("Project Settings")

                if !config.description.isEmpty {
                    Text("· \(config.description)")
                        .font(BinderTheme.captionFont)
                        .foregroundStyle(BinderTheme.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if appState.selectedProjectSlug != nil {
                Picker("View", selection: $activeTab) {
                    ForEach(WorkspaceTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 370)
            }
        }
        .padding(.horizontal, BinderTheme.spacingMD)
        .padding(.vertical, BinderTheme.spacingSM)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sidebar: some View {
        List(selection: Binding(
            get: { appState.selectedProjectSlug },
            set: { slug in
                guard let slug, slug != appState.selectedProjectSlug else { return }
                requestNavigation(.project(slug, settings: false))
            }
        )) {
            Section("Projects") {
                ForEach(appState.projects, id: \.slug) { project in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(project.name)
                                .font(BinderTheme.bodyFont.weight(.medium))
                            Text("~\(project.totalTokens) tok")
                                .font(BinderTheme.captionFont)
                                .foregroundStyle(BinderTheme.textSecondary)
                        }
                        Spacer()
                        if project.inboxCount > 0 {
                            Text("\(project.inboxCount)")
                                .font(BinderTheme.badgeFont)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(BinderTheme.accent.opacity(0.18), in: Capsule())
                        }
                    }
                    .tag(project.slug)
                    .contextMenu {
                        Button("Project Settings…") {
                            requestNavigation(.project(project.slug, settings: true))
                        }
                        Divider()
                        Button("Delete Project…", role: .destructive) {
                            projectToDelete = project
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private var detailArea: some View {
        if let slug = appState.selectedProjectSlug {
            switch activeTab {
            case .inbox:
                inboxSortView(projectSlug: slug)
            case .sections:
                sectionsEditorView(projectSlug: slug)
            case .files:
                filesGalleryView(projectSlug: slug)
            case .proposals:
                proposalsListView(projectSlug: slug)
            case .history:
                historyView
                    .task(id: appState.historyRevision) {
                        await appState.loadHistory(project: slug, revision: appState.historyRevision)
                    }
            }
        } else {
            ContentUnavailableView(
                "No Project Selected",
                systemImage: "folder",
                description: Text("Create a project with the + button to start collecting clips and sections.")
            )
        }
    }

    private func inboxSortView(projectSlug: String) -> some View {
        HSplitView {
            VStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
                Text("Inbox (\(appState.inboxClips.count))")
                    .font(BinderTheme.titleFont)
                    .padding([.top, .horizontal], BinderTheme.spacingMD)

                if appState.inboxClips.isEmpty {
                    ContentUnavailableView(
                        "Inbox Empty",
                        systemImage: "tray",
                        description: Text("Press \(appState.hotKeyManager.combo(for: .captureSelection).displayString) in any app to clip text, images, or files here.")
                    )
                } else {
                    List(appState.inboxClips, id: \.id) { clip in
                        VStack(alignment: .leading, spacing: BinderTheme.spacingXS) {
                            HStack {
                                Image(systemName: clip.kind == .file ? "doc.fill" : "text.alignleft")
                                    .font(BinderTheme.captionFont)
                                    .foregroundStyle(BinderTheme.accent)
                                Text(clip.sourceApp ?? "Clip")
                                    .font(BinderTheme.captionFont.weight(.semibold))
                                if let title = clip.sourceTitle {
                                    Text("· \(title)")
                                        .font(BinderTheme.captionFont)
                                        .foregroundStyle(BinderTheme.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text("~\(clip.tokens) tok")
                                    .font(BinderTheme.badgeFont)
                                    .foregroundStyle(BinderTheme.textSecondary)
                            }
                            if let note = clip.note, !note.isEmpty {
                                Text(note)
                                    .font(BinderTheme.captionFont.italic())
                                    .foregroundStyle(BinderTheme.accent)
                            }
                            if clip.kind == .file, let fileRef = clip.file,
                               let img = loadProjectImage(projectSlug: projectSlug, relativeOrAbsPath: fileRef) {
                                Image(nsImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(maxHeight: 90)
                                    .clipShape(RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
                            } else {
                                Text(clip.body.trimmingCharacters(in: .whitespacesAndNewlines))
                                    .font(BinderTheme.bodyFont)
                                    .lineLimit(3)
                            }
                        }
                        .padding(.vertical, 4)
                        .draggable(clip.id)
                        .contextMenu {
                            Menu("File into section…") {
                                ForEach(appState.sections, id: \.slug) { sec in
                                    Button(sec.title) {
                                        appState.fileClip(project: projectSlug, clipID: clip.id, intoSection: sec.slug)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .frame(minWidth: 320)

            VStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
                Text("Drop onto a Section to File")
                    .font(BinderTheme.titleFont)
                    .padding([.top, .horizontal], BinderTheme.spacingMD)

                ScrollView {
                    VStack(spacing: BinderTheme.spacingSM) {
                        ForEach(appState.sections, id: \.slug) { section in
                            let isTargeted = hoveredSectionSlug == section.slug
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(section.title)
                                        .font(BinderTheme.bodyFont.weight(.medium))
                                    Text("~\(section.estimatedTokens) tok")
                                        .font(BinderTheme.captionFont)
                                        .foregroundStyle(BinderTheme.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.down.doc")
                                    .foregroundStyle(isTargeted ? BinderTheme.accent : BinderTheme.textSecondary)
                            }
                            .padding(BinderTheme.spacingMD)
                            .background(
                                isTargeted ? BinderTheme.accent.opacity(0.14) : BinderTheme.surfaceSecondary,
                                in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusMD)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusMD)
                                    .stroke(isTargeted ? BinderTheme.accent : BinderTheme.surfaceBorder, lineWidth: isTargeted ? 2 : 1)
                            )
                            .dropDestination(for: String.self) { clipIDs, _ in
                                for id in clipIDs {
                                    appState.fileClip(project: projectSlug, clipID: id, intoSection: section.slug)
                                }
                                return !clipIDs.isEmpty
                            } isTargeted: { targeted in
                                hoveredSectionSlug = targeted ? section.slug : nil
                            }
                        }
                    }
                    .padding(BinderTheme.spacingMD)
                }
            }
            .frame(minWidth: 240, maxWidth: 320)
        }
    }

    private func sectionsEditorView(projectSlug: String) -> some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack {
                    Text("Sections")
                        .font(BinderTheme.captionFont.weight(.semibold))
                        .foregroundStyle(BinderTheme.textSecondary)
                    Spacer()
                    Button {
                        showNewSectionSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .help("Add Section")
                }
                .padding(.horizontal, BinderTheme.spacingMD)
                .padding(.vertical, BinderTheme.spacingSM)

                Divider()

                List(appState.sections, id: \.slug, selection: Binding(
                    get: { selectedSectionSlug },
                    set: { nextSlug in
                        guard let nextSlug, nextSlug != selectedSectionSlug else { return }
                        requestNavigation(.section(nextSlug))
                    }
                )) { section in
                    HStack {
                        Text(section.title)
                            .font(BinderTheme.bodyFont)
                        if section.style == .log {
                            Text("log")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(BinderTheme.textSecondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(BinderTheme.surfaceSecondary, in: Capsule())
                        }
                        Spacer()
                        Text("~\(section.estimatedTokens)")
                            .font(BinderTheme.badgeFont)
                            .foregroundStyle(BinderTheme.textSecondary)
                    }
                    .tag(section.slug)
                    .contextMenu {
                        Button("Rename…") {
                            sectionToRename = section
                        }
                        Divider()
                        Button("Move Up") {
                            appState.moveSection(project: projectSlug, section: section.slug, offset: -1)
                        }
                        Button("Move Down") {
                            appState.moveSection(project: projectSlug, section: section.slug, offset: 1)
                        }
                        Divider()
                        Button("Delete…", role: .destructive) {
                            sectionToDelete = section
                        }
                    }
                }
            }
            .frame(minWidth: 190, maxWidth: 250)

            if let section = appState.sections.first(where: { $0.slug == selectedSectionSlug }) {
                VStack(spacing: 0) {
                    if recoveredDraft {
                        Label("Recovered unsaved edits", systemImage: "arrow.counterclockwise")
                            .font(BinderTheme.captionFont)
                            .padding(.top, BinderTheme.spacingSM)
                    }
                    if hasExternalDiskConflict {
                        HStack(spacing: BinderTheme.spacingSM) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .foregroundStyle(BinderTheme.warningText)
                            Text("This section changed on disk while you had unsaved edits.")
                                .font(BinderTheme.captionFont)
                            Spacer()
                            Button("Reload from Disk") {
                                clearDraft()
                                draftMarkdown = section.content
                                lastLoadedContent = section.content
                                lastLoadedVersion = section.baseVersion
                                hasExternalDiskConflict = false
                            }
                            .controlSize(.small)
                            Button("Keep Mine") {
                                lastLoadedVersion = section.baseVersion
                                hasExternalDiskConflict = false
                                flushDraft()
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, BinderTheme.spacingMD)
                        .padding(.vertical, 6)
                        .background(BinderTheme.warningBackground)
                        Divider()
                    }

                    HStack {
                        Text(section.title)
                            .font(BinderTheme.titleFont)
                        Text("· ~\(appState.store.estimator.estimate(draftMarkdown)) tok")
                            .font(BinderTheme.badgeFont)
                            .foregroundStyle(BinderTheme.textSecondary)
                        if isDraftDirty {
                            Text("· Unsaved")
                                .font(BinderTheme.captionFont)
                                .foregroundStyle(BinderTheme.warningText)
                        }
                        Spacer()
                        Toggle("Preview", isOn: $showPreview)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        Button("Save") {
                            _ = saveDraft()
                        }
                        .keyboardShortcut("s", modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!isDraftDirty)
                    }
                    .padding(BinderTheme.spacingMD)

                    Divider()

                    if showPreview {
                        SectionMarkdownPreview(
                            markdown: draftMarkdown,
                            projectURL: appState.store.projectURL(for: projectSlug)
                        )
                    } else {
                        TextEditor(text: Binding(
                            get: { draftMarkdown },
                            set: { text in
                                draftMarkdown = text
                                draftWrite?.cancel()
                                draftWrite = Task { @MainActor in
                                    do { try await Task.sleep(for: .milliseconds(300)) }
                                    catch { return }
                                    persistDraft()
                                }
                            }
                        ))
                            .font(BinderTheme.monoFont)
                            .padding(BinderTheme.spacingSM)
                    }
                }
            } else {
                ContentUnavailableView("Select a section", systemImage: "doc.text")
            }
        }
    }

    private func filesGalleryView(projectSlug: String) -> some View {
        Group {
            if appState.projectFiles.isEmpty {
                ContentUnavailableView(
                    "No Files Yet",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("Captured images, PDFs, audio, video, and other files appear here.")
                )
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 240), spacing: 14)], spacing: 14) {
                        ForEach(appState.projectFiles, id: \.path) { url in
                            VStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
                                Group {
                                    if isImageFile(url), let img = ImageThumbnailCache.shared.image(for: url) {
                                        Image(nsImage: img)
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .frame(maxWidth: .infinity, minHeight: 110, maxHeight: 130)
                                    } else {
                                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .frame(width: 56, height: 56)
                                            .frame(maxWidth: .infinity, minHeight: 110, maxHeight: 130)
                                    }
                                }
                                .background(Color.black.opacity(0.15), in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))

                                Text(url.lastPathComponent)
                                    .font(BinderTheme.captionFont.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                HStack {
                                    Text(fileSizeString(url))
                                        .font(BinderTheme.captionFont)
                                        .foregroundStyle(BinderTheme.textSecondary)
                                    Spacer()
                                    Button("Open") {
                                        NSWorkspace.shared.open(url)
                                    }
                                    .controlSize(.mini)
                                    Button("Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                    .controlSize(.mini)
                                }
                            }
                            .padding(BinderTheme.spacingSM)
                            .background(BinderTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusMD))
                            .overlay(
                                RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusMD)
                                    .stroke(BinderTheme.surfaceBorder, lineWidth: 1)
                            )
                        }
                    }
                    .padding(BinderTheme.spacingLG)
                }
            }
        }
    }

    private func proposalsListView(projectSlug: String) -> some View {
        let records = appState.proposalWatcher.allRecords.filter { $0.request.project == projectSlug }
        return Group {
            if records.isEmpty {
                ContentUnavailableView(
                    "No Proposals Yet",
                    systemImage: "sparkles",
                    description: Text("When Claude Code or Antigravity proposes changes via binder-mcp, they appear here.")
                )
            } else {
                List(records) { record in
                    HStack(spacing: BinderTheme.spacingMD) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(record.request.agent)
                                    .font(BinderTheme.bodyFont.weight(.semibold))
                                Text("· \(record.request.ops.map(\.opName).joined(separator: ", "))")
                                    .font(BinderTheme.captionFont)
                                    .foregroundStyle(BinderTheme.textSecondary)
                                statusPill(record.status)
                            }
                            Text(record.request.reason)
                                .font(BinderTheme.bodyFont)
                            if let note = record.result?.note, !note.isEmpty {
                                Text("Note: \(note)")
                                    .font(BinderTheme.captionFont.italic())
                                    .foregroundStyle(BinderTheme.textSecondary)
                            }
                            HStack(spacing: 8) {
                                Text(record.request.created.formatted(date: .abbreviated, time: .shortened))
                                    .font(BinderTheme.captionFont)
                                    .foregroundStyle(BinderTheme.textSecondary)
                                if let hash = record.result?.commitHash {
                                    Text(String(hash.prefix(7)))
                                        .font(BinderTheme.badgeFont)
                                        .foregroundStyle(BinderTheme.textSecondary)
                                }
                            }
                        }
                        Spacer()
                        if record.status == .pending || record.status == .deferred {
                            Button("Review") {
                                appState.proposalWatcher.reopenForReview(record: record)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func statusPill(_ status: ProposalStatus) -> some View {
        let color: Color
        switch status {
        case .applied: color = .green
        case .pending, .deferred: color = .orange
        case .rejected, .stale, .expired, .failed: color = .red
        }
        return Text(status.rawValue)
            .font(BinderTheme.badgeFont)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
    }

    private var historyView: some View {
        Group {
            if appState.historyCommits == nil {
                ProgressView("Loading history…")
            } else if appState.historyCommits?.isEmpty == true {
                ContentUnavailableView("No History Yet", systemImage: "clock")
            } else {
                List(appState.historyCommits ?? [], id: \.hash) { commit in
                    HStack(spacing: BinderTheme.spacingMD) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(commit.subject)
                                .font(BinderTheme.bodyFont.weight(.medium))
                            HStack(spacing: BinderTheme.spacingSM) {
                                Text(commit.shortHash)
                                    .font(BinderTheme.badgeFont)
                                Text(commit.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(BinderTheme.captionFont)
                            }
                            .foregroundStyle(BinderTheme.textSecondary)
                        }
                        Spacer()
                        Button("Revert") {
                            commitToRevertFiles = appState.git.touchedFiles(forCommit: commit.hash)
                            commitToRevert = commit
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func requestNavigation(_ destination: Destination) {
        if case .project(let slug, true) = destination, slug == appState.selectedProjectSlug {
            showProjectSettingsSheet = true
        } else if isDraftDirty {
            pendingDestination = destination
        } else {
            navigate(to: destination)
        }
    }

    private func navigate(to destination: Destination) {
        switch destination {
        case .section(let slug):
            selectedSectionSlug = slug
            syncSelectedSection(force: true)
        case .project(let slug, let settings):
            appState.selectProject(slug)
            showProjectSettingsSheet = settings && appState.selectedProjectSlug == slug
        case .newProject:
            showNewProjectSheet = true
        }
    }

    private func saveDraft() -> Bool {
        guard let project = appState.selectedProjectSlug,
              let section = selectedSectionSlug,
              let version = lastLoadedVersion,
              let savedVersion = appState.saveSection(
                project: project, section: section, baseVersion: version, content: draftMarkdown
              ) else { return false }
        clearDraft()
        lastLoadedVersion = savedVersion
        lastLoadedContent = draftMarkdown
        hasExternalDiskConflict = false
        return true
    }

    private func clearDraft() {
        draftWrite?.cancel()
        recoveredDraft = false
        do { try draftFile?.write(nil) }
        catch { appState.lastError = "Could not remove recovery copy. " + error.localizedDescription }
    }

    private func flushDraft() {
        draftWrite?.cancel()
        persistDraft()
    }

    private func persistDraft() {
        guard let version = lastLoadedVersion else { return }
        guard isDraftDirty else { clearDraft(); return }
        do { try draftFile?.write(SectionDraft(baseVersion: version, content: draftMarkdown)) }
        catch { appState.lastError = "Could not save recovery copy. " + error.localizedDescription }
    }

    private func syncSelectedSection(force: Bool) {
        guard !appState.sections.isEmpty else {
            if isDraftDirty { flushDraft() }
            draftFile = nil
            recoveredDraft = false
            selectedSectionSlug = nil
            draftMarkdown = ""
            lastLoadedContent = ""
            lastLoadedVersion = nil
            hasExternalDiskConflict = false
            return
        }
        if selectedSectionSlug == nil || !appState.sections.contains(where: { $0.slug == selectedSectionSlug }) {
            selectedSectionSlug = appState.sections.first?.slug
        }
        guard let current = appState.sections.first(where: { $0.slug == selectedSectionSlug }) else { return }
        guard let project = appState.selectedProjectSlug else { return }
        let file = DraftFile(directory: appState.store.binderMetaURL.appendingPathComponent("drafts"),
                             project: project, section: current.slug)
        if force || file != draftFile {
            if isDraftDirty && file != draftFile { flushDraft() }
            draftWrite?.cancel()
            draftFile = file
            recoveredDraft = false
            draftMarkdown = current.content
            lastLoadedContent = current.content
            lastLoadedVersion = current.baseVersion
            hasExternalDiskConflict = false
            do {
                if let copy = try file.read() {
                    if copy.content == current.content {
                        clearDraft()
                    } else {
                        draftMarkdown = copy.content
                        lastLoadedVersion = copy.baseVersion
                        hasExternalDiskConflict = copy.baseVersion != current.baseVersion
                        recoveredDraft = true
                    }
                }
            } catch {
                appState.lastError = "Could not recover draft. " + error.localizedDescription
            }
        } else if lastLoadedVersion != current.baseVersion {
            if !isDraftDirty {
                draftMarkdown = current.content
                lastLoadedContent = current.content
                lastLoadedVersion = current.baseVersion
                hasExternalDiskConflict = false
            } else {
                hasExternalDiskConflict = true
            }
        }
    }

    private func isImageFile(_ url: URL) -> Bool {
        ["png", "jpg", "jpeg", "webp", "gif", "heic"].contains(url.pathExtension.lowercased())
    }

    private func loadProjectImage(projectSlug: String, relativeOrAbsPath: String) -> NSImage? {
        let url = relativeOrAbsPath.hasPrefix("/")
            ? URL(fileURLWithPath: relativeOrAbsPath)
            : appState.store.projectURL(for: projectSlug).appendingPathComponent(relativeOrAbsPath)
        guard isImageFile(url) else { return nil }
        return ImageThumbnailCache.shared.image(for: url)
    }

    private func fileSizeString(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}

/// Renders block-level markdown (# headings, > quotes, - bullets, inline bold/code)
/// alongside inline `![alt](../files/...)` images and clickable file attachments.
private struct SectionMarkdownPreview: View {
    let markdown: String
    let projectURL: URL

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case quote(id: Int, text: String)
        case bullet(id: Int, text: String)
        case text(id: Int, content: String)
        case image(id: Int, alt: String, url: URL)
        case fileLink(id: Int, label: String, url: URL)

        var id: Int {
            switch self {
            case .heading(let id, _, _), .quote(let id, _), .bullet(let id, _),
                 .text(let id, _), .image(let id, _, _), .fileLink(let id, _, _):
                return id
            }
        }
    }

    private var blocks: [Block] {
        var result: [Block] = []
        var textBuffer: [String] = []
        var nextID = 0

        func flushText() {
            let joined = textBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.text(id: nextID, content: joined))
                nextID += 1
            }
            textBuffer.removeAll()
        }

        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("<!--") && trimmed.hasSuffix("-->") {
                continue
            }
            if trimmed.isEmpty {
                flushText()
                continue
            }
            if let (isImage, label, target) = parseMarkdownMediaLine(trimmed),
               let url = resolveLocalURL(target) {
                flushText()
                if isImage {
                    result.append(.image(id: nextID, alt: label, url: url))
                } else {
                    result.append(.fileLink(id: nextID, label: label, url: url))
                }
                nextID += 1
            } else if trimmed.hasPrefix("### ") {
                flushText()
                result.append(.heading(id: nextID, level: 3, text: String(trimmed.dropFirst(4))))
                nextID += 1
            } else if trimmed.hasPrefix("## ") {
                flushText()
                result.append(.heading(id: nextID, level: 2, text: String(trimmed.dropFirst(3))))
                nextID += 1
            } else if trimmed.hasPrefix("# ") {
                flushText()
                result.append(.heading(id: nextID, level: 1, text: String(trimmed.dropFirst(2))))
                nextID += 1
            } else if trimmed.hasPrefix("> ") {
                flushText()
                result.append(.quote(id: nextID, text: String(trimmed.dropFirst(2))))
                nextID += 1
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushText()
                result.append(.bullet(id: nextID, text: String(trimmed.dropFirst(2))))
                nextID += 1
            } else {
                textBuffer.append(line)
            }
        }
        flushText()
        return result
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
                ForEach(blocks) { block in
                    switch block {
                    case .heading(_, let level, let text):
                        Text(LocalizedStringKey(text))
                            .font(level == 1 ? .title.bold() : (level == 2 ? .title2.bold() : .title3.weight(.semibold)))
                            .padding(.top, level == 1 ? 6 : 4)
                            .textSelection(.enabled)
                    case .quote(_, let text):
                        HStack(alignment: .top, spacing: 8) {
                            Rectangle()
                                .fill(BinderTheme.accent.opacity(0.6))
                                .frame(width: 3)
                            Text(LocalizedStringKey(text))
                                .font(BinderTheme.bodyFont.italic())
                                .foregroundStyle(BinderTheme.textSecondary)
                                .textSelection(.enabled)
                        }
                    case .bullet(_, let text):
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                                .font(BinderTheme.bodyFont.bold())
                            Text(LocalizedStringKey(text))
                                .font(BinderTheme.bodyFont)
                                .textSelection(.enabled)
                        }
                    case .text(_, let content):
                        Text(LocalizedStringKey(content))
                            .font(BinderTheme.bodyFont)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    case .image(_, let alt, let url):
                        VStack(alignment: .leading, spacing: 4) {
                            if let img = ImageThumbnailCache.shared.image(for: url) {
                                Image(nsImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(maxWidth: 480, maxHeight: 320)
                                    .clipShape(RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusMD))
                                    .onTapGesture { NSWorkspace.shared.open(url) }
                            }
                            HStack(spacing: BinderTheme.spacingSM) {
                                Text(alt)
                                    .font(BinderTheme.captionFont)
                                    .foregroundStyle(BinderTheme.textSecondary)
                                Button("Open") { NSWorkspace.shared.open(url) }
                                    .controlSize(.mini)
                            }
                        }
                    case .fileLink(_, let label, let url):
                        HStack(spacing: BinderTheme.spacingSM) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                .resizable()
                                .frame(width: 22, height: 22)
                            Text(label)
                                .font(BinderTheme.bodyFont.weight(.medium))
                            Spacer()
                            Button("Open") { NSWorkspace.shared.open(url) }
                                .controlSize(.small)
                            Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                .controlSize(.small)
                        }
                        .padding(BinderTheme.spacingSM)
                        .background(BinderTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
                    }
                }
            }
            .padding(BinderTheme.spacingLG)
        }
    }

    private func parseMarkdownMediaLine(_ line: String) -> (isImage: Bool, label: String, target: String)? {
        let isImage = line.hasPrefix("![")
        let prefix = isImage ? "![" : "["
        guard line.hasPrefix(prefix),
              let mid = line.range(of: "]("),
              line.hasSuffix(")") else {
            return nil
        }
        let labelStart = line.index(line.startIndex, offsetBy: prefix.count)
        let label = String(line[labelStart..<mid.lowerBound])
        let targetEnd = line.index(before: line.endIndex)
        var target = String(line[mid.upperBound..<targetEnd])
        // Support CommonMark angle-bracket destinations for paths with spaces: `(<../files/my shot.png>)`
        if target.hasPrefix("<") && target.hasSuffix(">") {
            target = String(target.dropFirst().dropLast())
        }
        guard target.contains("files/") || target.hasPrefix("/") else { return nil }
        return (isImage, label, target)
    }

    private func resolveLocalURL(_ target: String) -> URL? {
        if target.hasPrefix("/") {
            return URL(fileURLWithPath: target)
        }
        let cleaned = target.hasPrefix("../") ? String(target.dropFirst(3)) : target
        let url = projectURL.appendingPathComponent(cleaned)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

private struct NewProjectSheet: View {
    let appState: BinderAppState
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var description: String = ""
    @State private var repoPath: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingMD) {
            Text("New Project")
                .font(.headline)

            TextField("Project name (e.g. Acme API)", text: $name)
                .textFieldStyle(.roundedBorder)
            TextField("Short description (optional)", text: $description)
                .textFieldStyle(.roundedBorder)
            TextField("Linked repo path (optional, e.g. ~/code/acme-api)", text: $repoPath)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Create") {
                    appState.createProject(name: name, description: description, repo: repoPath)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(BinderTheme.spacingLG)
        .frame(width: 400)
    }
}

private struct NewSectionSheet: View {
    let appState: BinderAppState
    let projectSlug: String
    @Environment(\.dismiss) private var dismiss

    @State private var title: String = ""
    @State private var style: SectionStyle = .prose

    var body: some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingMD) {
            Text("New Section")
                .font(.headline)

            TextField("Section title (e.g. Systems, Runbooks, Company)", text: $title)
                .textFieldStyle(.roundedBorder)

            Picker("Style", selection: $style) {
                Text("Prose (living doc)").tag(SectionStyle.prose)
                Text("Log (dated entries, newest first)").tag(SectionStyle.log)
            }
            .pickerStyle(.segmented)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add") {
                    appState.addSection(project: projectSlug, title: title, style: style)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(BinderTheme.spacingLG)
        .frame(width: 380)
    }
}

private struct RenameSectionSheet: View {
    let appState: BinderAppState
    let projectSlug: String
    let section: SectionContent
    @Environment(\.dismiss) private var dismiss

    @State private var title: String

    init(appState: BinderAppState, projectSlug: String, section: SectionContent) {
        self.appState = appState
        self.projectSlug = projectSlug
        self.section = section
        _title = State(initialValue: section.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingMD) {
            Text("Rename Section")
                .font(.headline)

            TextField("Section title", text: $title)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    appState.renameSection(project: projectSlug, section: section.slug, newTitle: title)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(BinderTheme.spacingLG)
        .frame(width: 360)
    }
}
