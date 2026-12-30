import AppKit
import BinderCore
import SwiftUI
import QuickLook

struct MainWindowView: View {
    let appState: BinderAppState

    @State private var showPalette = false
    @State private var showContext = false
    @State private var previewURL: URL?
    @State private var selectedClips: Set<String> = []
    @State private var archiveSelection = false
    @State private var deleteSelection = false
    @State private var inboxScope: InboxScope = .inbox
    @State private var clipToRemove: Clip?
    @State private var fileToRemove: URL?
    @State private var showSidebar: Bool = true

    private enum InboxScope: Hashable {
        case inbox
        case archived
    }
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
        case searchResult(String, String)
        case project(String, settings: Bool)
        case newProject
    }

    @State private var pendingDestination: Destination?
    @State private var editorMode: EditorMode = .edit
    @State private var showNewProjectSheet: Bool = false
    @State private var showProjectSettingsSheet: Bool = false
    @State private var showNewSectionSheet: Bool = false
    @State private var sectionToRename: SectionContent?
    @State private var sectionToDelete: SectionContent?
    @State private var projectToDelete: ProjectSummary?
    @State private var commitToRevert: GitCommit?
    @State private var commitToRevertFiles: [String] = []
    @State private var hoveredSectionSlug: String?

    private struct DraftChange: Equatable {
        let file: DraftFile?
        let edits: String?
    }

    private var draftChange: DraftChange {
        DraftChange(file: draftFile, edits: isDraftDirty ? draftMarkdown : nil)
    }

    private var isDraftDirty: Bool {
        draftMarkdown != lastLoadedContent
    }

    @State private var focusMode = false
    @State private var sectionFilter = ""
    @State private var inboxFilter = ""

    private var sidebarVisible: Bool { showSidebar && !focusMode }

    var body: some View {
        VStack(spacing: 0) {
            topChromeBar
            if let err = appState.lastError {
                errorBanner(err)
            }
            dueDeadlineBanner
            Divider()
            HSplitView {
                if sidebarVisible {
                    WorkspaceSidebar(
                        state: appState, tab: $activeTab,
                        select: { requestNavigation(.project($0, settings: false)) },
                        settings: { requestNavigation(.project($0, settings: true)) },
                        delete: { projectToDelete = $0 },
                        createProject: { requestNavigation(.newProject) }
                    )
                    .frame(minWidth: 185, idealWidth: 200, maxWidth: 238)
                }
                detailArea
                    .frame(minWidth: 565, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: BinderTheme.mainWindowMinWidth, minHeight: BinderTheme.mainWindowMinHeight)
        .disabled(showPalette)
        .accessibilityHidden(showPalette)
        .overlay {
            if showPalette {
                ZStack {
                    Color.black.opacity(0.36)
                        .contentShape(Rectangle())
                        .onTapGesture { showPalette = false }
                    CommandPalette(state: appState, cancel: { showPalette = false }) { action in
                        showPalette = false
                        executePaletteAction(action)
                    }
                    .contentShape(Rectangle())
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .shadow(color: .black.opacity(0.28), radius: 22, y: 8)
                    .onExitCommand { showPalette = false }
                }
            }
        }
        .quickLookPreview($previewURL)
        .sheet(isPresented: $showContext) {
            if let project = appState.selectedProjectSlug, let config = appState.selectedProjectConfig {
                ContextInspector(state: appState, project: project, config: config)
            }
        }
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
            "Remove Clip from Binder?",
            isPresented: Binding(
                get: { clipToRemove != nil },
                set: { if !$0 { clipToRemove = nil } }
            ),
            presenting: clipToRemove
        ) { clip in
            Button("Remove", role: .destructive) {
                if let slug = appState.selectedProjectSlug {
                    if appState.removeClips(project: slug, ids: [clip.id]) {
                        selectedClips.remove(clip.id)
                    }
                }
                clipToRemove = nil
            }
            Button("Cancel", role: .cancel) {
                clipToRemove = nil
            }
        } message: { clip in
            if clip.kind == .file {
                Text("Removes \"\(clip.sourceTitle ?? clip.id)\" from this project's Binder context (including Binder's internal copy and section links). Your original file outside Binder is not touched, and you can undo this in History.")
            } else {
                Text("Removes this clip from Binder and search. You can still recover it from History.")
            }
        }
        .alert(
            "Remove File from Binder?",
            isPresented: Binding(
                get: { fileToRemove != nil },
                set: { if !$0 { fileToRemove = nil } }
            ),
            presenting: fileToRemove
        ) { url in
            Button("Remove", role: .destructive) {
                if let slug = appState.selectedProjectSlug {
                    appState.removeProjectFile(project: slug, fileURL: url)
                }
                fileToRemove = nil
            }
            Button("Cancel", role: .cancel) {
                fileToRemove = nil
            }
        } message: { url in
            Text("Removes \"\(url.lastPathComponent)\" from this project's Binder context (including Binder's internal copy, clip record, and section links). Your original file outside Binder is not touched, and you can undo this in History.")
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
            .disabled(hasExternalDiskConflict)
            Button("Discard Changes", role: .destructive) {
                clearDraft()
                syncSelectedSection(force: true)
                navigate(to: destination)
            }
            Button("Keep Editing", role: .cancel) {}
        } message: { _ in
            Text(hasExternalDiskConflict
                ? "The file changed on disk. Keep editing to resolve the conflict, or discard your edits."
                : "Save your edits before leaving this section?")
        }
        .onAppear {
            appState.refreshAll()
            syncSelectedSection(force: draftFile == nil)
            consumePendingSectionJumpIfNeeded()
        }
        .onDisappear { flushDraft() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            flushDraft()
        }
        .onChange(of: appState.pendingSectionJump) { _, _ in
            consumePendingSectionJumpIfNeeded()
        }
        .onChange(of: draftChange) { previous, current in
            // Loading a different section must never clear its recovery copy.
            guard previous.file == current.file else { return }
            if current.edits == nil {
                clearDraft()
            } else {
                scheduleDraftWrite()
            }
        }
        .onChange(of: activeTab) { _, tab in if tab != .sections { focusMode = false } }
        .onChange(of: appState.selectedProjectSlug) { _, _ in
            selectedClips.removeAll()
            inboxScope = .inbox
            sectionFilter = ""
            inboxFilter = ""
            focusMode = false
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

    @ViewBuilder
    private var dueDeadlineBanner: some View {
        let currentSlug = appState.selectedProjectSlug
        let currentUrgent = appState.selectedProjectDueItems.filter(\.isAtOrPastDue)
        let otherProjectAlerts = appState.projects.filter { proj in
            proj.slug != currentSlug && !proj.atOrPastDueItems.isEmpty
        }

        if !currentUrgent.isEmpty, let projectSlug = currentSlug {
            let blockingCount = currentUrgent.filter(\.isBlocking).count
            let isHardLock = blockingCount > 0
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: BinderTheme.spacingSM) {
                    Image(systemName: isHardLock ? "exclamationmark.octagon.fill" : "bell.badge.fill")
                        .foregroundStyle(isHardLock ? BinderTheme.dangerText : BinderTheme.warningText)
                    Text(isHardLock
                        ? "DEADLINE LOCK ACTIVE — \(blockingCount) due item(s) at or past due date (blocking unrelated agent section writes until resolved)"
                        : "REVIEW CHECK-IN DUE — \(currentUrgent.count) review item(s) at or past due date")
                        .font(BinderTheme.captionFont.weight(.bold))
                        .foregroundStyle(BinderTheme.textPrimary)
                    Spacer()
                }

                ForEach(Array(currentUrgent.prefix(4).enumerated()), id: \.offset) { _, item in
                    let tagLabel: String = {
                        if item.kind == .due {
                            return item.isOverdue ? "OVERDUE \(item.dueDate)" : "DUE TODAY \(item.dueDate)"
                        } else {
                            return item.isOverdue ? "REVIEW OVERDUE \(item.dueDate)" : "REVIEW TODAY \(item.dueDate)"
                        }
                    }()
                    let singleLine = item.line
                        .replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)

                    HStack(spacing: BinderTheme.spacingSM) {
                        Text(tagLabel)
                            .font(BinderTheme.badgeFont)
                            .foregroundStyle(item.isBlocking ? BinderTheme.dangerText : BinderTheme.warningText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                (item.isBlocking ? BinderTheme.dangerText : BinderTheme.warningText).opacity(0.16),
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                        Text("\(item.sectionTitle) (L\(item.lineNumber)):")
                            .font(BinderTheme.captionFont.weight(.semibold))
                            .foregroundStyle(BinderTheme.textPrimary)
                        Text(singleLine)
                            .font(BinderTheme.captionFont)
                            .foregroundStyle(BinderTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(singleLine)
                        Spacer(minLength: 8)
                        Button("Open \(item.sectionTitle)") {
                            requestNavigation(.searchResult(projectSlug, item.sectionSlug))
                        }
                        .controlSize(.mini)
                        .buttonStyle(.borderedProminent)
                        .tint(item.isBlocking ? .red : .orange)
                    }
                }

                if currentUrgent.count > 4, let firstOverflow = currentUrgent.dropFirst(4).first {
                    HStack {
                        Text("+\(currentUrgent.count - 4) more due/overdue item(s) in this project")
                            .font(BinderTheme.captionFont)
                            .foregroundStyle(BinderTheme.textSecondary)
                        Spacer()
                        Button("Open \(firstOverflow.sectionTitle)") {
                            requestNavigation(.searchResult(projectSlug, firstOverflow.sectionSlug))
                        }
                        .controlSize(.mini)
                    }
                }
            }
            .padding(.horizontal, BinderTheme.spacingMD)
            .padding(.vertical, 8)
            .background(isHardLock ? BinderTheme.dangerBackground : BinderTheme.warningBackground)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(isHardLock ? BinderTheme.dangerBorder : BinderTheme.warningBorder)
                    .frame(height: 1)
            }
        }

        if !otherProjectAlerts.isEmpty {
            HStack(spacing: BinderTheme.spacingSM) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(BinderTheme.warningText)
                Text("Other projects with due/overdue items:")
                    .font(BinderTheme.captionFont.weight(.semibold))
                    .foregroundStyle(BinderTheme.textPrimary)
                ForEach(otherProjectAlerts.prefix(3), id: \.slug) { proj in
                    if let firstItem = proj.atOrPastDueItems.first {
                        Button("\(proj.name) (\(proj.atOrPastDueItems.count)) → \(firstItem.sectionTitle)") {
                            requestNavigation(.searchResult(proj.slug, firstItem.sectionSlug))
                        }
                        .controlSize(.mini)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, BinderTheme.spacingMD)
            .padding(.vertical, 5)
            .background(BinderTheme.warningBackground.opacity(0.75))
        }
    }

    private func consumePendingSectionJumpIfNeeded() {
        guard let target = appState.pendingSectionJump else { return }
        appState.pendingSectionJump = nil
        requestNavigation(.searchResult(target.projectSlug, target.sectionSlug))
    }

    private var topChromeBar: some View {
        HStack(spacing: 12) {
            Button {
                if focusMode {
                    focusMode = false
                    showSidebar = true
                } else {
                    showSidebar.toggle()
                }
            } label: {
                Label("Toggle Sidebar", systemImage: "sidebar.left").labelStyle(.iconOnly)
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .help("Toggle Sidebar (⌃⌘S)")

            Button { showPalette = true } label: {
                Label("Search and Commands", systemImage: "magnifyingglass").labelStyle(.iconOnly)
            }
            .keyboardShortcut("k", modifiers: .command)
            .help("Search all projects and run commands (⌘K)")
            Divider().frame(height: 18)
            if let config = appState.selectedProjectConfig {
                Text(config.name).font(.headline).lineLimit(1).help(config.name)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                Menu {
                    ForEach(WorkspaceTab.allCases) { tab in
                        Button { activeTab = tab } label: {
                            Label(tab.rawValue, systemImage: tab.symbol)
                        }
                        .keyboardShortcut(tab.shortcut, modifiers: .command)
                    }
                } label: {
                    Label(activeTab.rawValue, systemImage: activeTab.symbol)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                if !config.description.isEmpty {
                    Text(config.description).lineLimit(1).font(.callout)
                        .foregroundStyle(.secondary).layoutPriority(-1).help(config.description)
                }
                Spacer()
                if activeTab == .sections {
                    Button { focusMode.toggle() } label: {
                        Label(focusMode ? "Exit Focus" : "Focus",
                              systemImage: focusMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                    .help("Toggle editor focus (⌥⌘F)")
                }
                Button { showContext = true } label: {
                    Label("Context", systemImage: "square.stack.3d.up")
                }
                .help("Inspect agent context (⇧⌘C)")
                .keyboardShortcut("c", modifiers: [.command, .shift])
                Button { showProjectSettingsSheet = true } label: {
                    Label("Project Settings", systemImage: "gearshape").labelStyle(.iconOnly)
                }
                .help("Project Settings")
            } else {
                Text("Binder").font(.headline)
                Spacer()
                Button("New Project…") { requestNavigation(.newProject) }
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(.bar)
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
                description: Text("Choose New Project to start collecting clips and sections.")
            )
        }
    }

    private var filteredClips: [Clip] {
        let source = inboxScope == .inbox ? appState.inboxClips : appState.archivedClips
        let term = inboxFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return source }
        return source.filter { clip in
            [clip.sourceApp, clip.sourceTitle, clip.sourceURL, clip.note, clip.file, clip.body]
                .contains { $0?.localizedStandardContains(term) == true }
        }
    }

    private func inboxActions(project: String, matches: [Clip]) -> some View {
        let ids = matches.map(\.id).filter { selectedClips.contains($0) }
        return HStack {
            Button(ids.count == matches.count ? "Clear" : "Select All") {
                selectedClips = ids.count == matches.count ? [] : Set(matches.map(\.id))
            }
            Text("\(ids.count) selected").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Menu("File into…") {
                ForEach(appState.sections, id: \.slug) { section in
                    Button(section.title) {
                        if appState.organize(project: project, ids: ids, section: section.slug) {
                            selectedClips.removeAll()
                        }
                    }
                }
            }
            .fixedSize()
            .disabled(ids.isEmpty || appState.sections.isEmpty)
            Button { archiveSelection = true } label: {
                Label("Archive", systemImage: "archivebox").labelStyle(.iconOnly)
            }
            .help("Archive selected clips")
            .disabled(ids.isEmpty)
            .confirmationDialog("Archive \(ids.count) selected clips?", isPresented: $archiveSelection, titleVisibility: .visible) {
                Button("Archive") {
                    if appState.organize(project: project, ids: ids, section: nil) {
                        selectedClips.removeAll()
                    }
                }
            }
            Button(role: .destructive) { deleteSelection = true } label: {
                Label("Remove from Binder", systemImage: "trash").labelStyle(.iconOnly)
            }
            .help("Remove selected clips from Binder")
            .disabled(ids.isEmpty)
            .confirmationDialog(
                "Remove \(ids.count) selected clip(s) from Binder?",
                isPresented: $deleteSelection,
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    if appState.removeClips(project: project, ids: ids) {
                        selectedClips.removeAll()
                    }
                }
            } message: {
                Text("Removes selected clips and Binder's internal file copies. Original files outside Binder are never deleted, and you can undo this in History.")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
    }

    private func inboxSortView(projectSlug: String) -> some View {
        HSplitView {
            VStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
                HStack {
                    Text(inboxScope == .inbox ? "Inbox" : "Archived").font(.title2.weight(.semibold))
                    if !appState.archivedClips.isEmpty || inboxScope == .archived {
                        Picker("Scope", selection: $inboxScope) {
                            Text("Inbox (\(appState.inboxClips.count))").tag(InboxScope.inbox)
                            Text("Archived (\(appState.archivedClips.count))").tag(InboxScope.archived)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    Spacer()
                    WorkspaceFilter(prompt: "Filter clips", text: $inboxFilter)
                        .frame(maxWidth: 220)
                }
                .padding([.top, .horizontal], BinderTheme.spacingMD)

                let matches = filteredClips
                if inboxScope == .archived {
                    if appState.archivedClips.isEmpty {
                        ContentUnavailableView(
                            "No Archived Clips",
                            systemImage: "archivebox",
                            description: Text("Filed and archived clips appear here so you can restore or remove them from Binder.")
                        )
                    } else if matches.isEmpty {
                        ContentUnavailableView.search(text: inboxFilter)
                    } else {
                        List(matches, id: \.id) { clip in
                            HStack(alignment: .top, spacing: BinderTheme.spacingSM) {
                                VStack(alignment: .leading, spacing: BinderTheme.spacingXS) {
                                    HStack {
                                        Image(systemName: clip.kind == .file ? "doc.fill" : "text.alignleft")
                                            .font(BinderTheme.captionFont)
                                            .foregroundStyle(BinderTheme.textSecondary)
                                        Text(clip.sourceApp ?? "Clip")
                                            .font(BinderTheme.captionFont.weight(.semibold))
                                        if let label = clip.sourceTitle ?? clip.sourceURL, !label.isEmpty {
                                            Text("· \(label)")
                                                .font(BinderTheme.captionFont)
                                                .foregroundStyle(BinderTheme.textSecondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text(clip.contentTokens.map { (clip.tokensExact ? "" : "~") + $0.formatted() + " tok" } ?? "Tokens unavailable")
                                            .font(BinderTheme.badgeFont)
                                            .foregroundStyle(BinderTheme.textSecondary)
                                    }
                                    if let note = clip.note, !note.isEmpty {
                                        Text(note)
                                            .font(BinderTheme.captionFont.italic())
                                            .foregroundStyle(BinderTheme.accent)
                                    }
                                    Text(clip.body.trimmingCharacters(in: .whitespacesAndNewlines))
                                        .font(BinderTheme.bodyFont)
                                        .lineLimit(2)
                                }
                                VStack(spacing: 4) {
                                    Button("Restore") {
                                        appState.restoreArchivedClip(project: projectSlug, clipID: clip.id)
                                    }
                                    .controlSize(.mini)
                                    Button(role: .destructive) {
                                        clipToRemove = clip
                                    } label: {
                                        Label("Remove", systemImage: "trash").labelStyle(.iconOnly)
                                    }
                                    .controlSize(.mini)
                                    .help("Remove from Binder")
                                }
                            }
                            .padding(.vertical, 4)
                            .contextMenu {
                                Button("Restore to Inbox") {
                                    appState.restoreArchivedClip(project: projectSlug, clipID: clip.id)
                                }
                                Divider()
                                Button("Remove from Binder…", role: .destructive) {
                                    clipToRemove = clip
                                }
                            }
                        }
                    }
                } else if appState.inboxClips.isEmpty {
                    ContentUnavailableView(
                        "Inbox Empty",
                        systemImage: "tray",
                        description: Text("Press \(appState.hotKeyManager.combo(for: .captureSelection).displayString) in any app to clip text, images, or files here.")
                    )
                } else if matches.isEmpty {
                    ContentUnavailableView.search(text: inboxFilter)
                } else {
                    inboxActions(project: projectSlug, matches: matches)
                    List(matches, id: \.id, selection: $selectedClips) { clip in
                        VStack(alignment: .leading, spacing: BinderTheme.spacingXS) {
                            HStack {
                                Image(systemName: clip.kind == .file ? "doc.fill" : "text.alignleft")
                                    .font(BinderTheme.captionFont)
                                    .foregroundStyle(BinderTheme.accent)
                                Text(clip.sourceApp ?? "Clip")
                                    .font(BinderTheme.captionFont.weight(.semibold))
                                if let label = clip.sourceTitle ?? clip.sourceURL, !label.isEmpty {
                                    Text("· \(label)")
                                        .font(BinderTheme.captionFont)
                                        .foregroundStyle(BinderTheme.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(clip.contentTokens.map { (clip.tokensExact ? "" : "~") + $0.formatted() + " tok" } ?? "Tokens unavailable")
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
                        .tag(clip.id)
                        .draggable(clip.id)
                        .contextMenu {
                            Menu("File into section…") {
                                ForEach(appState.sections, id: \.slug) { sec in
                                    Button(sec.title) {
                                        appState.fileClip(project: projectSlug, clipID: clip.id, intoSection: sec.slug)
                                    }
                                }
                            }
                            Divider()
                            Button("Remove from Binder…", role: .destructive) {
                                clipToRemove = clip
                            }
                        }
                    }
                }
            }
            .frame(minWidth: 320)
            .onChange(of: inboxFilter) { _, _ in selectedClips.removeAll() }
            .onChange(of: inboxScope) { _, _ in selectedClips.removeAll() }

            VStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
                Text("Drag clips here to file")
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

    private var filteredSections: [SectionContent] {
        let term = sectionFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? appState.sections : appState.sections.filter {
            $0.title.localizedStandardContains(term) || $0.slug.localizedStandardContains(term)
        }
    }

    private func sectionNavigator(projectSlug: String) -> some View {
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

            WorkspaceFilter(prompt: "Filter sections", text: $sectionFilter)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            Divider()

            List(filteredSections, id: \.slug, selection: Binding(
                get: { selectedSectionSlug },
                set: { nextSlug in
                    guard let nextSlug, nextSlug != selectedSectionSlug else { return }
                    requestNavigation(.section(nextSlug))
                }
            )) { section in
                HStack(spacing: 8) {
                    Image(systemName: section.style == .log ? "list.bullet.rectangle" : "doc.text")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(section.title).lineLimit(1).fontWeight(.medium)
                        if let purpose = section.purpose, !purpose.isEmpty {
                            Text(purpose).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        }
                        Text("~\(section.estimatedTokens.formatted()) tokens")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    let sectionUrgent = appState.selectedProjectDueItems.filter { $0.sectionSlug == section.slug && $0.isAtOrPastDue }
                    if !sectionUrgent.isEmpty {
                        let sectionBlocking = sectionUrgent.contains(where: \.isBlocking)
                        Image(systemName: sectionBlocking ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(sectionBlocking ? BinderTheme.dangerText : BinderTheme.warningText)
                            .font(.caption)
                            .help("\(sectionUrgent.count) due/overdue item(s) in \(section.title)")
                    }
                    if section.slug == selectedSectionSlug && isDraftDirty {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 7))
                            .accessibilityLabel("Unsaved changes")
                    }
                }
                .help(section.purpose.map { "\(section.title) — \($0)" } ?? section.title)
                .padding(.vertical, 5)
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
            .listStyle(.inset)
            .overlay {
                if filteredSections.isEmpty && !sectionFilter.isEmpty {
                    Text("No matching sections").foregroundStyle(.secondary)
                }
            }
        }
        .frame(minWidth: 170, idealWidth: 190, maxWidth: 220)
    }

    private func sectionsEditorView(projectSlug: String) -> some View {
        HSplitView {
            if !focusMode {
                sectionNavigator(projectSlug: projectSlug)
            }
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

                    SectionWorkspace(
                        section: section,
                        projectURL: appState.store.projectURL(for: projectSlug),
                        estimator: appState.store.estimator,
                        dirty: isDraftDirty,
                        conflict: hasExternalDiskConflict,
                        mode: $editorMode,
                        markdown: $draftMarkdown,
                        save: { _ = saveDraft() }
                    )
                }
            } else {
                ContentUnavailableView {
                    Label("No section selected", systemImage: "doc.text")
                } description: {
                    Text("Create a section to start writing.")
                } actions: {
                    Button("Add Section…") { showNewSectionSheet = true }
                }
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
                                    .font(BinderTheme.bodyFont.weight(.medium))
                                    .help(url.lastPathComponent)
                                    .lineLimit(2, reservesSpace: true)
                                    .truncationMode(.middle)

                                HStack {
                                    Text(fileSizeString(url))
                                        .font(BinderTheme.captionFont)
                                        .foregroundStyle(BinderTheme.textSecondary)
                                    Spacer()
                                    Button { previewURL = url } label: {
                                        Label("Quick Look", systemImage: "eye").labelStyle(.iconOnly)
                                    }
                                    .controlSize(.mini)
                                    .help("Quick Look")
                                    Button("Open") {
                                        NSWorkspace.shared.open(url)
                                    }
                                    .controlSize(.mini)
                                    Button("Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                    .controlSize(.mini)
                                    Button(role: .destructive) {
                                        fileToRemove = url
                                    } label: {
                                        Label("Remove from Binder", systemImage: "trash").labelStyle(.iconOnly)
                                    }
                                    .controlSize(.mini)
                                    .help("Remove from Binder (original file outside Binder is untouched)")
                                }
                            }
                            .padding(BinderTheme.spacingSM)
                            .background(BinderTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusMD))
                            .overlay(
                                RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusMD)
                                    .stroke(BinderTheme.surfaceBorder, lineWidth: 1)
                            )
                            .contextMenu {
                                Button("Quick Look") { previewURL = url }
                                Button("Open") { NSWorkspace.shared.open(url) }
                                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                Divider()
                                Button("Remove from Binder…", role: .destructive) {
                                    fileToRemove = url
                                }
                            }
                        }
                    }
                    .padding(BinderTheme.spacingLG)
                }
            }
        }
    }

    private func proposalsListView(projectSlug: String) -> some View {
        let records = appState.proposalWatcher.allRecords.filter { $0.request.project == projectSlug }
        let activeGrants = appState.proposalWatcher.activeTrustGrants(forProject: projectSlug)
        return VStack(spacing: 0) {
            if !activeGrants.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: BinderTheme.spacingSM) {
                        Image(systemName: "clock.badge.checkmark")
                            .foregroundStyle(BinderTheme.accent)
                        Text("Active 1-Hour Approvals")
                            .font(BinderTheme.captionFont.weight(.semibold))
                        Spacer()
                        Button("Revoke All") {
                            appState.proposalWatcher.revokeAllTrust(forProject: projectSlug)
                        }
                        .controlSize(.small)
                    }
                    ForEach(activeGrants) { grant in
                        HStack(spacing: 8) {
                            Text("\(grant.agent) · \(grant.opName) — expires \(grant.expiresAt.formatted(date: .omitted, time: .shortened)) (\(max(1, grant.remainingSeconds() / 60))m left)")
                                .font(BinderTheme.captionFont)
                                .foregroundStyle(BinderTheme.textSecondary)
                            Spacer()
                            Button("Revoke") {
                                appState.proposalWatcher.revokeTrust(id: grant.id)
                            }
                            .controlSize(.mini)
                        }
                    }
                }
                .padding(.horizontal, BinderTheme.spacingMD)
                .padding(.vertical, 8)
                .background(BinderTheme.surfaceSecondary)
                Divider()
            }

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
                            if let err = record.result?.error, !err.isEmpty {
                                Text(err)
                                    .font(BinderTheme.captionFont)
                                    .foregroundStyle(BinderTheme.warningText)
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
        case .rejected, .stale, .expired, .failed, .dueItemsBlocking: color = .red
        }
        return Text(status.rawValue)
            .font(BinderTheme.badgeFont)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
    }

    private var historyView: some View {
        VStack {
            if let slug = appState.selectedProjectSlug {
                let pending = appState.commitScheduler.hasPendingChanges(in: slug)
                HStack {
                    Text(pending ? "Local history pending" : "No queued changes")
                        .foregroundStyle(BinderTheme.textSecondary)
                    Spacer()
                    Button("Sync Now") {
                        appState.commitScheduler.flushNow(only: slug)
                    }
                    .disabled(!pending)
                    .help("Record this project’s queued saves and captures in local Git history. Nothing is uploaded.")
                }
                .padding()
            }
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

    private func executePaletteAction(_ action: PaletteAction) {
        switch action {
        case .about:
            AboutBinder.show()
        case .context:
            showContext = true
        case .tab(let tab):
            activeTab = tab
        case .newProject:
            requestNavigation(.newProject)
        case .newSection:
            showNewSectionSheet = true
        case .settings:
            showProjectSettingsSheet = true
        case .focus:
            activeTab = .sections
            focusMode = true
        case .project(let slug):
            if slug != appState.selectedProjectSlug {
                requestNavigation(.project(slug, settings: false))
            }
        case .section(let project, let section):
            if project == appState.selectedProjectSlug && section == selectedSectionSlug {
                activeTab = .sections
                sectionFilter = ""
            } else {
                requestNavigation(.searchResult(project, section))
            }
        case .clip(let project, let id):
            do {
                previewURL = try appState.store.findClipURL(project: project, clipID: id).url
            } catch {
                appState.lastError = error.localizedDescription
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
        case .searchResult(let project, let section):
            if project != appState.selectedProjectSlug { appState.selectProject(project) }
            guard project == appState.selectedProjectSlug else { return }
            guard appState.sections.contains(where: { $0.slug == section }) else {
                appState.lastError = "This section is no longer available."
                return
            }
            activeTab = .sections
            sectionFilter = ""
            selectedSectionSlug = section
            syncSelectedSection(force: true)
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

    private func scheduleDraftWrite() {
        draftWrite?.cancel()
        draftWrite = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            persistDraft()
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
        ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "tif"].contains(url.pathExtension.lowercased())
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
struct SectionMarkdownPreview: View {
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
            LazyVStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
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
    @State private var purpose: String = ""
    @State private var style: SectionStyle = .prose

    var body: some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingMD) {
            Text("New Section")
                .font(.headline)

            TextField("Section title (e.g. Systems, Runbooks, Company)", text: $title)
                .textFieldStyle(.roundedBorder)

            TextField("1-line purpose for agents (optional)", text: $purpose)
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
                    appState.addSection(project: projectSlug, title: title, style: style, purpose: purpose)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(BinderTheme.spacingLG)
        .frame(width: 400)
    }
}

private struct RenameSectionSheet: View {
    let appState: BinderAppState
    let projectSlug: String
    let section: SectionContent
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var purpose: String

    init(appState: BinderAppState, projectSlug: String, section: SectionContent) {
        self.appState = appState
        self.projectSlug = projectSlug
        self.section = section
        _title = State(initialValue: section.title)
        _purpose = State(initialValue: section.purpose ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingMD) {
            Text("Edit Section")
                .font(.headline)

            TextField("Section title", text: $title)
                .textFieldStyle(.roundedBorder)

            TextField("1-line purpose for agents (optional)", text: $purpose)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    appState.renameSection(
                        project: projectSlug,
                        section: section.slug,
                        newTitle: title,
                        newPurpose: purpose,
                        updatePurpose: true
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(BinderTheme.spacingLG)
        .frame(width: 390)
    }
}
