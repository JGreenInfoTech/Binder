import AppKit
import BinderCore
import Foundation
import Observation

@MainActor
@Observable
final class BinderAppState {
    let store: BinderStore
    let git: GitRepository
    let commitScheduler: CaptureCommitScheduler
    let hotKeyManager: GlobalHotKeyManager
    let proposalWatcher: ProposalWatcher
    private var appLock: AppLock?

    var projects: [ProjectSummary] = []
    var recentProjectSlugs: [String] = []
    var selectedProjectSlug: String?
    var selectedProjectConfig: ProjectConfig?
    var inboxClips: [Clip] = []
    var sections: [SectionContent] = []
    var projectFiles: [URL] = []
    var historyCommits: [GitCommit] = []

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
    var lastError: String?

    var onRequestOpenCapture: ((CapturedInput?, URL?) -> Void)?

    private let recentKey = "binder.recentProjectSlugs"
    private let alwaysShowSectionPickerKey = "binder.alwaysShowSectionPicker"
    private let showInDockKey = "binder.showInDock"

    init(rootURL: URL? = nil) {
        let store = BinderStore(rootURL: rootURL)
        self.store = store
        self.git = GitRepository(rootURL: store.rootURL)
        self.commitScheduler = CaptureCommitScheduler(git: self.git)
        self.hotKeyManager = GlobalHotKeyManager()
        var quietCheck: () -> Bool = { false }
        self.proposalWatcher = ProposalWatcher(store: store, git: self.git, isQuietMode: { quietCheck() })
        self.recentProjectSlugs = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        if UserDefaults.standard.object(forKey: alwaysShowSectionPickerKey) == nil {
            self.alwaysShowSectionPicker = true
        } else {
            self.alwaysShowSectionPicker = UserDefaults.standard.bool(forKey: alwaysShowSectionPickerKey)
        }
        self.showInDock = UserDefaults.standard.bool(forKey: showInDockKey)

        quietCheck = { [weak self] in self?.quietMode ?? false }
        self.proposalWatcher.onStoreMutated = { [weak self] in
            self?.refreshAll()
        }

        do {
            try store.initializeIfNeeded()
            self.appLock = try? AppLock.acquire(at: store.appLockURL, quietMode: false)
        } catch {
            self.lastError = error.localizedDescription
        }

        refreshAll()
        self.proposalWatcher.start()
    }

    func shutdown() {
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
                selectedProjectSlug = orderedProjectsForPicker.first?.slug
            }
            refreshSelectedProject()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func selectProject(_ slug: String) {
        selectedProjectSlug = slug
        refreshSelectedProject()
    }

    func refreshSelectedProject() {
        guard let slug = selectedProjectSlug else {
            selectedProjectConfig = nil
            inboxClips = []
            sections = []
            projectFiles = []
            historyCommits = []
            return
        }
        do {
            let config = try store.loadProjectConfig(slug: slug)
            selectedProjectConfig = config
            inboxClips = try store.listInbox(project: slug)
            let map = try store.readAllSections(project: slug)
            sections = config.sections.compactMap { map[$0.slug] }
            let filesDir = store.filesURL(for: slug)
            if let urls = try? FileManager.default.contentsOfDirectory(
                at: filesDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                projectFiles = urls.sorted { lhs, rhs in
                    let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return d1 > d2
                }
            } else {
                projectFiles = []
            }
            historyCommits = try git.log(projectSlug: slug, limit: 50)
            lastError = nil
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
            markProjectUsed(slug)
            selectedProjectSlug = slug
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func captureText(
        project slug: String,
        text: String,
        sourceApp: String?,
        sourceTitle: String?,
        note: String?,
        fileIntoSection sectionSlug: String? = nil
    ) {
        do {
            let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (clip, path) = try store.addTextClip(
                project: slug,
                text: text,
                sourceApp: sourceApp,
                sourceTitle: sourceTitle,
                note: (cleanNote?.isEmpty ?? true) ? nil : cleanNote
            )
            if let sectionSlug {
                let touched = try store.fileClip(project: slug, clipID: clip.id, intoSection: sectionSlug)
                _ = try git.commit(paths: touched, actor: "user", reason: "Capture and file clip \(clip.id) into \(sectionSlug)")
            } else {
                commitScheduler.enqueue(project: slug, paths: [path])
            }
            markProjectUsed(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func captureFile(project slug: String, fileURL: URL, note: String? = nil, fileIntoSection sectionSlug: String? = nil) {
        do {
            let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (clip, touched) = try store.addFileClip(
                project: slug,
                sourceFileURL: fileURL,
                note: (cleanNote?.isEmpty ?? true) ? nil : cleanNote
            )
            if let sectionSlug {
                let fileTouched = try store.fileClip(project: slug, clipID: clip.id, intoSection: sectionSlug)
                let allPaths = Array(Set(touched + fileTouched))
                _ = try git.commit(paths: allPaths, actor: "user", reason: "Capture and file \(fileURL.lastPathComponent) into \(sectionSlug)")
            } else {
                commitScheduler.enqueue(project: slug, paths: touched)
            }
            markProjectUsed(slug)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func captureImageData(project slug: String, pngData: Data, note: String? = nil, fileIntoSection sectionSlug: String? = nil) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipboard-\(BinderUtilities.generateShortID()).png")
        do {
            try pngData.write(to: tempURL)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            captureFile(project: slug, fileURL: tempURL, note: note, fileIntoSection: sectionSlug)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func fileClip(project slug: String, clipID: String, intoSection sectionSlug: String) {
        do {
            let touched = try store.fileClip(project: slug, clipID: clipID, intoSection: sectionSlug)
            _ = try git.commit(paths: touched, actor: "user", reason: "File clip \(clipID) into \(sectionSlug)")
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func saveSection(project slug: String, section sectionSlug: String, baseVersion: String, content: String) {
        do {
            let path = try store.updateSection(
                project: slug,
                section: sectionSlug,
                baseVersion: baseVersion,
                newContent: content
            )
            _ = try git.commit(paths: [path], actor: "user", reason: "Edit \(sectionSlug)")
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func addSection(project slug: String, title: String, style: SectionStyle) {
        do {
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else { return }
            let (_, touched) = try store.createSection(
                project: slug,
                title: cleanTitle,
                style: style == .log ? .log : nil
            )
            _ = try git.commit(paths: touched, actor: "user", reason: "Add section \(cleanTitle)")
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func renameSection(project slug: String, section sectionSlug: String, newTitle: String) {
        do {
            let path = try store.renameSection(project: slug, section: sectionSlug, newTitle: newTitle)
            _ = try git.commit(paths: [path], actor: "user", reason: "Rename section \(sectionSlug) to \(newTitle)")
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
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func deleteSection(project slug: String, section sectionSlug: String, baseVersion: String) {
        do {
            let touched = try store.deleteSection(project: slug, section: sectionSlug, baseVersion: baseVersion)
            _ = try git.commit(paths: touched, actor: "user", reason: "Delete section \(sectionSlug)")
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func revertCommit(_ commit: GitCommit) {
        do {
            _ = try git.revert(commitHash: commit.hash)
            refreshAll()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func sectionsForProject(_ slug: String) -> [SectionDefinition] {
        (try? store.loadProjectConfig(slug: slug).sections) ?? []
    }
}
