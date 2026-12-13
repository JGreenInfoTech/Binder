import BinderCore
import Foundation

/// Watches `~/Binder/<project>/sections/` and `project.yaml` for edits made in external editors
/// (e.g., VS Code or Obsidian), reindexes `.binder/index.sqlite` incrementally, and commits
/// changed paths as an external edit.
@MainActor
final class ExternalEditWatcher {
    private let store: BinderStore
    private let git: GitRepository
    private var pollTask: Task<Void, Never>?
    private var lastSnapshot: [String: FileFingerprint] = [:]
    private var suppressedUntil: Date = .distantPast

    var onExternalEditDetected: (([String]) -> Void)?
    var onError: ((String) -> Void)?

    private struct FileFingerprint: Equatable {
        let mtime: TimeInterval
        let size: Int
    }

    init(store: BinderStore, git: GitRepository) {
        self.store = store
        self.git = git
    }

    func start() {
        lastSnapshot = captureSnapshot()
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { break }
                self?.checkForExternalChanges()
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Call after Binder.app makes its own store writes so they aren't misclassified as external edits.
    func refreshBaseline() {
        suppressedUntil = Date().addingTimeInterval(1.0)
        lastSnapshot = captureSnapshot()
    }

    private func checkForExternalChanges() {
        guard Date() >= suppressedUntil else { return }
        let current = captureSnapshot()
        guard current != lastSnapshot else { return }

        var changedByProject: [String: [String]] = [:]
        let allKeys = Set(current.keys).union(lastSnapshot.keys)
        for relPath in allKeys where current[relPath] != lastSnapshot[relPath] {
            if let slash = relPath.firstIndex(of: "/") {
                let project = String(relPath[..<slash])
                changedByProject[project, default: []].append(relPath)
            }
        }

        lastSnapshot = current
        guard !changedByProject.isEmpty else { return }

        let storeRef = self.store
        let gitRef = self.git
        let projectsTouched = Array(changedByProject.keys).sorted()

        Task.detached(priority: .utility) { [weak self] in
            var errors: [String] = []
            for (project, paths) in changedByProject {
                do {
                    _ = try gitRef.commit(paths: paths, actor: "external", reason: "External edit in \(project)")
                    try? SQLiteSearchIndex(dbURL: storeRef.indexSQLiteURL).reindexProject(project, from: storeRef)
                } catch {
                    errors.append(error.localizedDescription)
                }
            }
            await MainActor.run {
                if let firstErr = errors.first {
                    self?.onError?("External edit commit failed: \(firstErr)")
                }
                self?.onExternalEditDetected?(projectsTouched)
            }
        }
    }

    private func captureSnapshot() -> [String: FileFingerprint] {
        var map: [String: FileFingerprint] = [:]
        let fm = FileManager.default
        guard let slugs = try? store.listProjectSlugs() else { return map }

        for slug in slugs {
            let cfgURL = store.projectConfigURL(for: slug)
            if let fp = fingerprint(for: cfgURL) {
                map["\(slug)/project.yaml"] = fp
            }
            let secDir = store.sectionsURL(for: slug)
            if let urls = try? fm.contentsOfDirectory(at: secDir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) {
                for url in urls where url.pathExtension == "md" {
                    if let fp = fingerprint(for: url) {
                        map["\(slug)/sections/\(url.lastPathComponent)"] = fp
                    }
                }
            }
        }
        return map
    }

    private func fingerprint(for url: URL) -> FileFingerprint? {
        guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = vals.contentModificationDate else {
            return nil
        }
        return FileFingerprint(mtime: date.timeIntervalSince1970, size: vals.fileSize ?? 0)
    }
}
