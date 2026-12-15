import BinderCore
import Foundation
import Observation

/// Batches captured clip file paths and commits them to git every few minutes
/// (and flushes on quit) using explicit-path staging, surfacing any git error to the UI.
@MainActor
@Observable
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

    func hasPendingChanges(in project: String) -> Bool {
        pendingByProject[project]?.isEmpty == false
    }

    func flushNow(only slug: String? = nil) {
        timerTask?.cancel()
        timerTask = nil

        let snapshot = pendingByProject

        var committedAny = false
        for (project, paths) in snapshot where !paths.isEmpty && (slug == nil || slug == project) {
            let sorted = Array(paths).sorted()
            let label = sorted.contains { $0.contains("/sections/") } ? "Record saved changes" : "Capture clips"
            do {
                _ = try git.commit(paths: sorted, actor: "user", reason: "\(label) in \(project)")
                pendingByProject[project] = nil
                committedAny = true
            } catch {
                onError?("Local history pending for \(project). Will retry while Binder is open. \(error.localizedDescription)")
            }
        }
        if !pendingByProject.isEmpty { scheduleIfNeeded() }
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
