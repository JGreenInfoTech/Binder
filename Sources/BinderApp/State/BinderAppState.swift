import AppKit
import BinderCore
import Foundation
import Observation

struct SectionJumpTarget: Equatable, Sendable {
    let id = UUID()
    let projectSlug: String
    let sectionSlug: String
}

@MainActor
@Observable
final class BinderAppState {
    let store: BinderStore
    let git: GitRepository
    let commitScheduler: CaptureCommitScheduler
    let hotKeyManager: GlobalHotKeyManager
    let proposalWatcher: ProposalWatcher
    let externalEditWatcher: ExternalEditWatcher
    let dueNotificationManager = DueNotificationManager()
    private var appLock: AppLock?
    private var dayChangeObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    var projects: [ProjectSummary] = []
    var recentProjectSlugs: [String] = []
    var selectedProjectSlug: String?
    var selectedProjectConfig: ProjectConfig?
    var inboxClips: [Clip] = []
    var archivedClips: [Clip] = []
    var sections: [SectionContent] = []
    var selectedProjectDueItems: [DueReminderItem] = []
    var projectFiles: [URL] = []
    var pendingSectionJump: SectionJumpTarget?
    private(set) var historyRevision = 0
    var historyCommits: [GitCommit]?

    var quietMode: Bool = false
    var alwaysShowSectionPicker: Bool {
        didSet {
            UserDefaults.standard.set(alwaysShowSectionPicker, forKey: alwaysShowSectionPickerKey)
        }
    }
    var showInDock: Bool {
        didSet {
            UserDefaults.standard.set(showInDock, forKey: showInDockKey)
            applyDockVisibility()
        }
    }
    var preciseTokenCountingEnabled: Bool {
        didSet {
            UserDefaults.standard.set(preciseTokenCountingEnabled, forKey: preciseTokenCountingKey)
        }
    }
    var preciseTokenModel: String {
        didSet {
            UserDefaults.standard.set(preciseTokenModel, forKey: preciseTokenModelKey)
        }
    }
    var lastError: String?

    var onRequestOpenCapture: ((CapturedInput?, URL?) -> Void)?
    var onDueStatusChanged: (() -> Void)?

    private let recentKey = "binder.recentProjectSlugs"
    private let alwaysShowSectionPickerKey = "binder.alwaysShowSectionPicker"
    private let showInDockKey = "binder.showInDock"
    private let preciseTokenCountingKey = "binder.preciseTokenCounting"
    private let preciseTokenModelKey = "binder.preciseTokenModel"
    private let tunedCharsPerTokenKey = "binder.tunedCharsPerToken"

    init(rootURL: URL? = nil, existingLock: AppLock? = nil) {
        let savedRatio = UserDefaults.standard.double(forKey: "binder.tunedCharsPerToken")
        let estimator = TokenEstimator(charsPerToken: savedRatio > 0 ? savedRatio : 3.0)
        let store = BinderStore(rootURL: rootURL, estimator: estimator)
        self.store = store
        self.git = GitRepository(rootURL: store.rootURL)
        self.commitScheduler = CaptureCommitScheduler(git: self.git)
        self.hotKeyManager = GlobalHotKeyManager()
        var quietCheck: () -> Bool = { false }
        self.proposalWatcher = ProposalWatcher(store: store, git: self.git, isQuietMode: { quietCheck() })
        self.externalEditWatcher = ExternalEditWatcher(store: store, git: self.git)
        self.recentProjectSlugs = UserDefaults.standard.stringArray(forKey: recentKey) ?? []

        if UserDefaults.standard.object(forKey: alwaysShowSectionPickerKey) == nil {
            self.alwaysShowSectionPicker = true
        } else {
            self.alwaysShowSectionPicker = UserDefaults.standard.bool(forKey: alwaysShowSectionPickerKey)
        }
        self.showInDock = UserDefaults.standard.bool(forKey: showInDockKey)
        self.preciseTokenCountingEnabled = UserDefaults.standard.bool(forKey: preciseTokenCountingKey)
        self.preciseTokenModel = UserDefaults.standard.string(forKey: preciseTokenModelKey) ?? AnthropicTokenCounter.defaultModel

        quietCheck = { [weak self] in self?.quietMode ?? false }

        self.commitScheduler.onError = { [weak self] msg in
            self?.lastError = msg
        }
        self.commitScheduler.onCommitted = { [weak self] in
            self?.refreshSelectedProject()
        }
        self.proposalWatcher.onStoreMutated = { [weak self] in
            self?.externalEditWatcher.refreshBaseline()
            self?.refreshAll()
        }
        self.proposalWatcher.onError = { [weak self] msg in
            self?.lastError = msg
        }
        self.externalEditWatcher.onExternalEditDetected = { [weak self] _ in
            self?.refreshAll()
        }
        self.externalEditWatcher.onError = { [weak self] msg in
            self?.lastError = msg
        }

        do {
            try store.initializeIfNeeded()
            if let existingLock {
                self.appLock = existingLock
            } else {
                self.appLock = try? AppLock.acquire(at: store.appLockURL, quietMode: false)
            }
        } catch {
            self.lastError = error.localizedDescription
        }

        refreshAll()
        self.proposalWatcher.start()
        self.externalEditWatcher.start()

        self.dayChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAll()
            }
        }
        self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAll()
            }
        }
    }

    func shutdown() {
        if let dayChangeObserver {
            NotificationCenter.default.removeObserver(dayChangeObserver)
            self.dayChangeObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        externalEditWatcher.stop()
        proposalWatcher.stop()
        commitScheduler.flushNow()
        appLock?.release()
        appLock = nil
    }

    func applyDockVisibility() {
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
        if showInDock {
            NSApp.applicationIconImage = Self.makeAppIcon()
        }
    }

    private static func makeAppIcon() -> NSImage {
        let size = NSSize(width: 256, height: 256)
        let image = NSImage(size: size)
        image.lockFocus()
        let rect = NSRect(origin: .zero, size: size).insetBy(dx: 16, dy: 16)
        let path = NSBezierPath(roundedRect: rect, xRadius: 52, yRadius: 52)
        NSColor.controlAccentColor.setFill()
        path.fill()

        if let symbol = NSImage(systemSymbolName: "tray.full.fill", accessibilityDescription: "Binder") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 112, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let rendered = symbol.withSymbolConfiguration(cfg) {
                let s = rendered.size
                let origin = NSPoint(x: (size.width - s.width) / 2, y: (size.height - s.height) / 2)
                rendered.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
        }
        image.unlockFocus()
        return image
    }

    func toggleQuietMode() {
        quietMode.toggle()
        try? appLock?.update(quietMode: quietMode)
        handleDueItemsUpdated()
    }

    var allAtOrPastDueItems: [(project: ProjectSummary, item: DueReminderItem)] {
        projects.flatMap { proj in
            proj.atOrPastDueItems.map { (proj, $0) }
        }
    }

    func requestJumpToSection(project: String, section: String) {
        pendingSectionJump = SectionJumpTarget(projectSlug: project, sectionSlug: section)
    }

    private func handleDueItemsUpdated() {
        dueNotificationManager.evaluateAndNotify(projects: projects, quietMode: quietMode)
        onDueStatusChanged?()
    }

    func clearError() {
        lastError = nil
    }

    var orderedProjectsForPicker: [ProjectSummary] {
        let rank = Dictionary(uniqueKeysWithValues: recentProjectSlugs.enumerated().map { ($1, $0) })
        return projects.sorted { lhs, rhs in
            let r1 = rank[lhs.slug] ?? Int.max
            let r2 = rank[rhs.slug] ?? Int.max
            if r1 != r2 { return r1 < r2 }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    func markProjectUsed(_ slug: String) {
        recentProjectSlugs.removeAll { $0 == slug }
        recentProjectSlugs.insert(slug, at: 0)
        UserDefaults.standard.set(recentProjectSlugs, forKey: recentKey)
    }

    func refreshAll() {
        do {
            projects = try store.listProjects()
            if selectedProjectSlug == nil || !projects.contains(where: { $0.slug == selectedProjectSlug }) {
                selectedProjectSlug = nil
                loadProject(nil)
                loadProject(orderedProjectsForPicker.first?.slug)
                return
            }
            refreshSelectedProject()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func selectProject(_ slug: String) {
        loadProject(slug)
    }

    func refreshSelectedProject() {
        loadProject(selectedProjectSlug)
    }

    private func loadProject(_ requestedSlug: String?) {
        guard let slug = requestedSlug else {
            selectedProjectConfig = nil
            inboxClips = []
            archivedClips = []
            sections = []
            selectedProjectDueItems = []
            projectFiles = []
            historyCommits = nil
            handleDueItemsUpdated()
            return
        }
        do {
            let config = try store.loadProjectConfig(slug: slug)
            let inbox = try store.listInbox(project: slug)
            let archive = try store.listArchive(project: slug)
            let map = try store.readAllSections(project: slug, config: config)
            let loadedSections = config.sections.compactMap { map[$0.slug] }
            let dueItems = ContextPackBuilder.scanDueReminders(config: config, sections: map)
            let files: [URL]
            let filesDir = store.filesURL(for: slug)
            if let urls = try? FileManager.default.contentsOfDirectory(
                at: filesDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                files = urls.sorted { lhs, rhs in
                    let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return d1 > d2
                }
            } else {
                files = []
            }
            selectedProjectSlug = slug
            selectedProjectConfig = config
            inboxClips = inbox
            archivedClips = archive
            sections = loadedSections
            selectedProjectDueItems = dueItems
            if let idx = projects.firstIndex(where: { $0.slug == slug }) {
                projects[idx].dueItems = dueItems
            }
            projectFiles = files
            historyCommits = nil
            historyRevision += 1
            handleDueItemsUpdated()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func loadHistory(project slug: String, revision: Int) async {
        let repository = git
        do {
            let commits = try await Task.detached(priority: .utility) {
                try repository.log(projectSlug: slug, limit: 50)
            }.value
            guard !Task.isCancelled, revision == historyRevision, slug == selectedProjectSlug else { return }
            historyCommits = commits
        } catch {
            guard !Task.isCancelled, revision == historyRevision, slug == selectedProjectSlug else { return }
            historyCommits = []
            lastError = error.localizedDescription
        }
    }

    private func reindexProjectInBackground(_ slug: String) {
        let storeRef = store
        Task.detached(priority: .utility) {
            try? SQLiteSearchIndex(dbURL: storeRef.indexSQLiteURL).reindexProject(slug, from: storeRef)
        }
    }

    private func countClipPreciselyIfEnabled(project slug: String, clip: Clip) {
        guard preciseTokenCountingEnabled else { return }
        guard let config = try? store.loadProjectConfig(slug: slug),
              config.preciseTokenCounting != false else { return }
        guard let apiKey = KeychainHelper.loadAnthropicAPIKey(), !apiKey.isEmpty else { return }

        let model = preciseTokenModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AnthropicTokenCounter.defaultModel
            : preciseTokenModel
        let storeRef = store
        let ratioKey = tunedCharsPerTokenKey

        Task.detached(priority: .utility) { [weak self] in
            let cache = SQLiteSearchIndex(dbURL: storeRef.indexSQLiteURL)
            let counter = AnthropicTokenCounter(apiKey: apiKey, model: model, cache: cache)
            do {
                let exact: Int
                var textCharCountForTuning: Int?

                if clip.kind == .file, let fileRef = clip.file, !fileRef.isEmpty {
                    let fileURL = fileRef.hasPrefix("/")
                        ? URL(fileURLWithPath: fileRef)
                        : storeRef.projectURL(for: slug).appendingPathComponent(fileRef)
                    let ext = fileURL.pathExtension.lowercased()
                    if ext == "pdf", let data = try? Data(contentsOf: fileURL) {
                        exact = try await counter.countMedia(data: data, mimeType: "application/pdf", isPDF: true)
                    } else if let mime = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp", "gif": "image/gif"][ext],
                              let data = try? Data(contentsOf: fileURL) {
                        exact = try await counter.countMedia(data: data, mimeType: mime, isPDF: false)
                    } else {
                        return // The attachment label does not measure its contents.
                    }
                } else {
                    exact = try await counter.countText(clip.body)
                    textCharCountForTuning = clip.body.count
                }

                _ = try? storeRef.updateClipTokens(project: slug, clipID: clip.id, tokens: exact, exact: true)
                if let chars = textCharCountForTuning, chars > 20, exact > 0 {
                    let tuned = storeRef.estimator.tuned(sampleCharCount: chars, exactTokens: exact)
                    UserDefaults.standard.set(tuned.charsPerToken, forKey: ratioKey)
                }
                await MainActor.run {
                    self?.refreshSelectedProject()
                }
            } catch {
                // Silent fallback to offline estimate on network error.
            }
        }
    }

    func deleteProject(slug: String) {
        do {
            let touched = try store.deleteProject(slug: slug)
            _ = try git.commit(paths: touched, actor: "user", reason: "Delete project \(slug)")
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            recentProjectSlugs.removeAll { $0 == slug }
            UserDefaults.standard.set(recentProjectSlugs, forKey: recentKey)
            if selectedProjectSlug == slug {
                selectedProjectSlug = nil
            }
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func createProject(name: String, description: String = "", repo: String? = nil) {
        do {
            let cleanRepo = repo?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (slug, _, touched) = try store.createProject(
                name: name,
                description: description,
                repo: (cleanRepo?.isEmpty ?? true) ? nil : cleanRepo
            )
            _ = try git.commit(paths: touched, actor: "user", reason: "Create project \(name)")
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            markProjectUsed(slug)
            selectProject(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func updateProjectConfig(slug: String, config: ProjectConfig) {
        do {
            let path = try store.saveProjectConfig(config, slug: slug)
            _ = try git.commit(paths: [path], actor: "user", reason: "Update project settings for \(slug)")
            externalEditWatcher.refreshBaseline()
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // Only failures before the clip exists are safe to retry as a new capture.
    enum CaptureOutcome {
        case saved
        case savedWithWarning(String)
    }

    func captureText(
        project slug: String, text: String, sourceApp: String?, sourceTitle: String?,
        note: String?, fileIntoSection sectionSlug: String? = nil
    ) throws -> CaptureOutcome {
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let (clip, path) = try store.addTextClip(
            project: slug, text: text, sourceApp: sourceApp, sourceTitle: sourceTitle,
            note: (cleanNote?.isEmpty ?? true) ? nil : cleanNote
        )
        return finishCapture(clip, project: slug, paths: [path], section: sectionSlug)
    }

    func captureFile(
        project slug: String, fileURL: URL, note: String? = nil, fileIntoSection sectionSlug: String? = nil
    ) throws -> CaptureOutcome {
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let (clip, paths) = try store.addFileClip(
            project: slug, sourceFileURL: fileURL,
            note: (cleanNote?.isEmpty ?? true) ? nil : cleanNote
        )
        return finishCapture(clip, project: slug, paths: paths, section: sectionSlug)
    }

    func captureImageData(
        project slug: String, pngData: Data, note: String? = nil, fileIntoSection sectionSlug: String? = nil
    ) throws -> CaptureOutcome {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipboard-\(BinderUtilities.generateShortID()).png")
        try pngData.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        return try captureFile(project: slug, fileURL: tempURL, note: note, fileIntoSection: sectionSlug)
    }

    private func finishCapture(
        _ clip: Clip, project slug: String, paths: [String], section: String?
    ) -> CaptureOutcome {
        defer {
            reindexProjectInBackground(slug)
            countClipPreciselyIfEnabled(project: slug, clip: clip)
            markProjectUsed(slug)
            refreshAll()
        }
        guard let section else {
            commitScheduler.enqueue(project: slug, paths: paths)
            return .saved
        }
        let filedPaths: [String]
        do {
            filedPaths = try store.fileClip(project: slug, clipID: clip.id, intoSection: section)
        } catch {
            commitScheduler.enqueue(project: slug, paths: paths)
            return .savedWithWarning("Clip saved. Check the inbox and \(section) before filing again. \(error.localizedDescription)")
        }
        do {
            _ = try git.commit(paths: Array(Set(paths + filedPaths)), actor: "user",
                               reason: "Capture and file clip \(clip.id) into \(section)")
            externalEditWatcher.refreshBaseline()
            return .saved
        } catch {
            return .savedWithWarning("Clip filed locally. Git could not record it. \(error.localizedDescription)")
        }
    }

    func organize(project: String, ids: [String], section: String?) -> Bool {
        guard selectedProjectSlug == project else { return false }
        do {
            try ProposalApplier(store: store, git: git).organizeInbox(project: project, ids: ids, section: section)
            externalEditWatcher.refreshBaseline()
            refreshAll()
            return true
        } catch {
            lastError = error.localizedDescription
            refreshAll()
            return false
        }
    }

    func fileClip(project slug: String, clipID: String, intoSection sectionSlug: String) {
        do {
            let touched = try store.fileClip(project: slug, clipID: clipID, intoSection: sectionSlug)
            _ = try git.commit(paths: touched, actor: "user", reason: "File clip \(clipID) into \(sectionSlug)")
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    @discardableResult
    func removeClips(project slug: String, ids: [String]) -> Bool {
        guard !ids.isEmpty else { return false }
        do {
            var touched: [String] = []
            for id in ids {
                touched.append(contentsOf: try store.deleteClip(project: slug, clipID: id))
            }
            var seen = Set<String>()
            let uniqueTouched = touched.filter { seen.insert($0).inserted }
            if !uniqueTouched.isEmpty {
                let label = ids.count == 1 ? "clip \(ids[0])" : "\(ids.count) clips"
                _ = try git.commit(paths: uniqueTouched, actor: "user", reason: "Remove \(label) from \(slug)")
            }
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            refreshAll()
            return true
        } catch {
            lastError = error.localizedDescription
            refreshAll()
            return false
        }
    }

    func removeProjectFile(project slug: String, fileURL: URL) {
        do {
            let touched = try store.removeProjectFile(project: slug, fileURL: fileURL)
            if !touched.isEmpty {
                _ = try git.commit(paths: touched, actor: "user", reason: "Remove \(fileURL.lastPathComponent) from \(slug)")
            }
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func restoreArchivedClip(project slug: String, clipID: String) {
        do {
            let touched = try store.restoreClipToInbox(project: slug, clipID: clipID)
            if !touched.isEmpty {
                _ = try git.commit(paths: touched, actor: "user", reason: "Restore clip \(clipID) to inbox")
            }
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func saveSection(project slug: String, section sectionSlug: String, baseVersion: String, content: String) -> String? {
        do {
            let path = try store.updateSection(
                project: slug,
                section: sectionSlug,
                baseVersion: baseVersion,
                newContent: content
            )
            do {
                _ = try git.commit(paths: [path], actor: "user", reason: "Edit \(sectionSlug)")
            } catch {
                commitScheduler.enqueue(project: slug, paths: [path])
                lastError = "Section saved locally. Binder will retry while open, or use History → Sync Now. \(error.localizedDescription)"
            }
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            refreshAll()
            return BinderUtilities.versionHash(for: content)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func addSection(project slug: String, title: String, style: SectionStyle, purpose: String? = nil) {
        do {
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else { return }
            let (_, touched) = try store.createSection(
                project: slug,
                title: cleanTitle,
                style: style == .log ? .log : nil,
                purpose: purpose
            )
            _ = try git.commit(paths: touched, actor: "user", reason: "Add section \(cleanTitle)")
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func renameSection(project slug: String, section sectionSlug: String, newTitle: String, newPurpose: String? = nil, updatePurpose: Bool = false) {
        do {
            let path = try store.renameSection(
                project: slug,
                section: sectionSlug,
                newTitle: newTitle,
                newPurpose: newPurpose,
                updatePurpose: updatePurpose
            )
            _ = try git.commit(paths: [path], actor: "user", reason: "Rename section \(sectionSlug) to \(newTitle)")
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func moveSection(project slug: String, section sectionSlug: String, offset: Int) {
        var slugs = sections.map(\.slug)
        guard let idx = slugs.firstIndex(of: sectionSlug) else { return }
        let target = idx + offset
        guard target >= 0 && target < slugs.count else { return }
        slugs.swapAt(idx, target)
        do {
            let path = try store.reorderSections(project: slug, order: slugs)
            _ = try git.commit(paths: [path], actor: "user", reason: "Reorder sections")
            externalEditWatcher.refreshBaseline()
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func deleteSection(project slug: String, section sectionSlug: String, baseVersion: String) {
        do {
            let touched = try store.deleteSection(project: slug, section: sectionSlug, baseVersion: baseVersion)
            _ = try git.commit(paths: touched, actor: "user", reason: "Delete section \(sectionSlug)")
            externalEditWatcher.refreshBaseline()
            reindexProjectInBackground(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func revertCommit(_ commit: GitCommit) {
        do {
            _ = try git.revert(commitHash: commit.hash)
            externalEditWatcher.refreshBaseline()
            if let slug = selectedProjectSlug {
                reindexProjectInBackground(slug)
            }
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func sectionsForProject(_ slug: String) -> [SectionDefinition] {
        (try? store.loadProjectConfig(slug: slug).sections) ?? []
    }
}
