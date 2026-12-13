import BinderCore
import Darwin
import Foundation
import Observation

struct PendingProposalItem: Identifiable, Sendable, Equatable {
    var id: String { request.id }
    let request: ProposalRequest
    let policy: PolicyLevel
    let preview: ProposalPreview
}

/// Watches `.binder/proposals/` for incoming agent proposal requests, enforces project policies
/// (auto-apply, burst limits, 1-hour trust windows, stale/expiry checks), and queues items needing review.
@MainActor
@Observable
final class ProposalWatcher {
    let store: BinderStore
    let queue: ProposalQueue
    let applier: ProposalApplier

    var pendingItems: [PendingProposalItem] = []
    var allRecords: [ProposalRecord] = []

    var onStoreMutated: (() -> Void)?
    var onPendingCountChanged: ((Int) -> Void)?
    var onNewReviewItemArrived: (() -> Void)?

    private var isQuietMode: () -> Bool
    private var dirFD: Int32 = -1
    private var dispatchSource: DispatchSourceFileSystemObject?
    private var pollTask: Task<Void, Never>?

    /// Auto-applied `add_clip` timestamps per agent (last 60 minutes) for burst-cap enforcement.
    private var recentAutoClipTimestamps: [String: [Date]] = [:]
    /// 1-hour trust windows keyed by `"\(agent)::\(opName)"` (only for `.ask` policies, never `.alwaysAsk`).
    private var trustWindows: [String: Date] = [:]
    /// IDs currently queued in `pendingItems` so we don't re-process them on every scan.
    private var queuedIDs: Set<String> = []

    init(store: BinderStore, git: GitRepository, isQuietMode: @escaping () -> Bool) {
        self.store = store
        self.queue = ProposalQueue(proposalsURL: store.proposalsURL)
        self.applier = ProposalApplier(store: store, git: git)
        self.isQuietMode = isQuietMode
    }

    func start() {
        try? store.initializeIfNeeded()
        startDirectoryWatcher()
        scanNow()

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { break }
                self?.scanNow()
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        dispatchSource?.cancel()
        dispatchSource = nil
        if dirFD >= 0 {
            close(dirFD)
            dirFD = -1
        }
    }

    func scanNow() {
        let pendingRequests = (try? queue.listPendingRequests()) ?? []
        var sawNewReviewItem = false

        for req in pendingRequests {
            guard !queuedIDs.contains(req.id) else { continue }
            if processIncoming(req) {
                sawNewReviewItem = true
            }
        }

        // Remove any queued items that were already decided on disk.
        let pendingIDSet = Set(pendingRequests.map(\.id))
        let beforeCount = pendingItems.count
        pendingItems.removeAll { !pendingIDSet.contains($0.id) }
        queuedIDs = Set(pendingItems.map(\.id))

        refreshAllRecords()

        if pendingItems.count != beforeCount || sawNewReviewItem {
            onPendingCountChanged?(pendingItems.count)
        }
        if sawNewReviewItem && !isQuietMode() {
            onNewReviewItemArrived?()
        }
    }

    func refreshAllRecords() {
        allRecords = (try? queue.listAllRecords(limit: 100)) ?? []
    }

    // MARK: - Review Decisions

    func approve(
        id: String,
        overrideOps: [ProposalOperation]? = nil,
        note: String? = nil,
        trustForOneHour: Bool = false
    ) {
        guard let idx = pendingItems.firstIndex(where: { $0.id == id }) else { return }
        let item = pendingItems[idx]

        if trustForOneHour && item.policy == .ask {
            let expiry = Date().addingTimeInterval(3600)
            for op in item.request.ops {
                trustWindows[trustKey(agent: item.request.agent, opName: op.opName)] = expiry
            }
        }

        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = applier.apply(
            item.request,
            overrideOps: overrideOps,
            reviewerNote: (cleanNote?.isEmpty ?? true) ? nil : cleanNote
        )
        try? queue.writeResult(result)

        pendingItems.remove(at: idx)
        queuedIDs.remove(id)
        refreshAllRecords()
        onPendingCountChanged?(pendingItems.count)
        onStoreMutated?()
    }

    /// Batch-approves all queued `.ask` proposals (never batches `.alwaysAsk`).
    func approveAllAsk(note: String? = nil) {
        let askIDs = pendingItems.filter { $0.policy == .ask }.map(\.id)
        for id in askIDs {
            approve(id: id, overrideOps: nil, note: note, trustForOneHour: false)
        }
    }

    func reject(id: String, note: String? = nil) {
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = ProposalResult(
            id: id,
            status: .rejected,
            note: (cleanNote?.isEmpty ?? true) ? nil : cleanNote
        )
        try? queue.writeResult(result)

        pendingItems.removeAll { $0.id == id }
        queuedIDs.remove(id)
        refreshAllRecords()
        onPendingCountChanged?(pendingItems.count)
    }

    /// Writes a `.deferred` result immediately so `binder-mcp` unblocks,
    /// while leaving the proposal available in the Proposals tab to review later.
    func deferProposal(id: String) {
        let result = ProposalResult(
            id: id,
            status: .deferred,
            note: "Deferred for later review."
        )
        try? queue.writeResult(result)

        pendingItems.removeAll { $0.id == id }
        queuedIDs.remove(id)
        refreshAllRecords()
        onPendingCountChanged?(pendingItems.count)
    }

    /// Re-queues a previously deferred proposal for review in the floating Review Panel.
    func reopenForReview(record: ProposalRecord) {
        guard !queuedIDs.contains(record.id) else {
            onNewReviewItemArrived?()
            return
        }
        guard let config = try? store.loadProjectConfig(slug: record.request.project),
              let preview = try? applier.preview(record.request) else {
            return
        }
        let policy = PolicyEvaluator.effectivePolicy(for: record.request, policies: config.policies)
        pendingItems.insert(PendingProposalItem(request: record.request, policy: policy, preview: preview), at: 0)
        queuedIDs.insert(record.id)
        onPendingCountChanged?(pendingItems.count)
        onNewReviewItemArrived?()
    }

    // MARK: - Policy Processing

    /// Returns `true` if the proposal was added to `pendingItems` for user review.
    private func processIncoming(_ req: ProposalRequest) -> Bool {
        let now = Date()

        if applier.isExpired(req, now: now) {
            try? queue.writeResult(ProposalResult(
                id: req.id,
                status: .expired,
                note: "Proposal expired after 7 days.",
                decidedAt: now
            ))
            return false
        }

        let config: ProjectConfig
        do {
            config = try store.loadProjectConfig(slug: req.project)
        } catch {
            try? queue.writeResult(ProposalResult(
                id: req.id,
                status: .failed,
                decidedAt: now,
                error: error.localizedDescription
            ))
            return false
        }

        let preview: ProposalPreview
        do {
            preview = try applier.preview(req)
        } catch {
            try? queue.writeResult(ProposalResult(
                id: req.id,
                status: .failed,
                decidedAt: now,
                error: error.localizedDescription
            ))
            return false
        }

        if preview.isStale {
            try? queue.writeResult(ProposalResult(
                id: req.id,
                status: .stale,
                note: preview.staleReason,
                decidedAt: now,
                error: preview.staleReason
            ))
            return false
        }

        let recentAutoCount = countRecentAutoClips(for: req.agent, now: now)
        let effective = PolicyEvaluator.effectivePolicy(
            for: req,
            policies: config.policies,
            recentAutoAppliedClips: recentAutoCount
        )

        let autoApplyViaTrust = (effective == .ask) && isTrustedForAllOps(req, now: now)

        if effective == .apply || autoApplyViaTrust {
            let result = applier.apply(req, now: now)
            try? queue.writeResult(result)
            if result.status == .applied {
                recordAutoClipsIfNeeded(req, now: now)
                onStoreMutated?()
            }
            return false
        }

        // Needs user review.
        pendingItems.append(PendingProposalItem(request: req, policy: effective, preview: preview))
        queuedIDs.insert(req.id)
        return true
    }

    private func trustKey(agent: String, opName: String) -> String {
        "\(agent)::\(opName)"
    }

    private func isTrustedForAllOps(_ req: ProposalRequest, now: Date) -> Bool {
        guard !req.ops.isEmpty else { return false }
        return req.ops.allSatisfy { op in
            if let expiry = trustWindows[trustKey(agent: req.agent, opName: op.opName)] {
                return expiry > now
            }
            return false
        }
    }

    private func countRecentAutoClips(for agent: String, now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-3600)
        let kept = (recentAutoClipTimestamps[agent] ?? []).filter { $0 > cutoff }
        recentAutoClipTimestamps[agent] = kept
        return kept.count
    }

    private func recordAutoClipsIfNeeded(_ req: ProposalRequest, now: Date) {
        let clipOps = req.ops.filter {
            if case .addClip = $0 { return true }
            return false
        }.count
        guard clipOps > 0 else { return }
        recentAutoClipTimestamps[req.agent, default: []].append(contentsOf: Array(repeating: now, count: clipOps))
    }

    private func startDirectoryWatcher() {
        let path = store.proposalsURL.path
        dirFD = open(path, O_EVTONLY)
        guard dirFD >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD,
            eventMask: [.write, .rename, .extend],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.scanNow()
            }
        }
        source.resume()
        dispatchSource = source
    }
}
