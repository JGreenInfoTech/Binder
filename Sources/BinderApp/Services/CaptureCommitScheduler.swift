import BinderCore
import Foundation

/// Batches captured clip file paths and commits them to git every few minutes
/// (and flushes on quit) using explicit-path staging, surfacing any git error to the UI.
@MainActor
final class CaptureCommitScheduler {
    private let git: GitRepository
    private let intervalSeconds: TimeInterval
    private var pendingByProject: [String: Set<String>] = [:]
    private var timerTask: Task<Void, Never>?
    var onError: ((String) -> Void)?
    var onCommitted: (() -> Void)?

    init(git: GitRepository, intervalSeconds: TimeInterval = 120) {
        self.git = git
        self.intervalSeconds = intervalSeconds
    }

    func enqueue(project: String, paths: [String]) {
        pendingByProject[project, default: []].formUnion(paths)
        scheduleIfNeeded()
    }

    func flushNow() {
        timerTask?.cancel()
        timerTask = nil

        let snapshot = pendingByProject
        pendingByProject.removeAll()

        var committedAny = false
        for (project, paths) in snapshot where !paths.isEmpty {
            let sorted = Array(paths).sorted()
            let count = sorted.filter { $0.contains("/inbox/") }.count
            let label = count == 1 ? "Capture 1 clip" : "Capture \(max(count, 1)) clips"
            do {
                _ = try git.commit(paths: sorted, actor: "user", reason: "\(label) in \(project)")
                committedAny = true
            } catch {
                onError?("Batched capture commit failed: \(error.localizedDescription)")
            }
        }
        if committedAny {
            onCommitted?()
        }
    }

    private func scheduleIfNeeded() {
        guard timerTask == nil else { return }
        let delay = intervalSeconds
        timerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.flushNow()
        }
    }
}
