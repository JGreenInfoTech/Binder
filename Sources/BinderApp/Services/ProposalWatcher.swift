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

/// Serializes disk/git/SQLite proposal applications off the main actor so concurrent `.autoApply` or user
/// approval actions execute strictly one-at-a-time and preserve `base_version` optimistic concurrency.
private actor ProposalApplyCoordinator {
    func applyAndWrite(
        applier: ProposalApplier,
        queue: ProposalQueue,
        request: ProposalRequest,
        overrideOps: [ProposalOperation]? = nil,
        reviewerNote: String? = nil,
        now: Date = Date(),
        enforceDueGate: Bool = true
    ) -> ProposalResult {
        let result = applier.apply(
            request,
            overrideOps: overrideOps,
            reviewerNote: reviewerNote,
            now: now,
            enforceDueGate: enforceDueGate
        )
        try? queue.writeResult(result)
        return result
    }
}

/// Watches `.binder/proposals/` for incoming agent proposal requests, delegates policy & trust
/// decisions to `BinderCore.ProposalPolicyEngine`, runs proposal application off the main thread,
/// and prunes decided proposals older than 30 days.
@MainActor
@Observable
final class ProposalWatcher {
    let store: BinderStore
    let queue: ProposalQueue
    let applier: ProposalApplier

    var pendingItems: [PendingProposalItem] = []
    var allRecords: [ProposalRecord] = []
    var activeTrustGrants: [TrustGrant] = []

    var onStoreMutated: (() -> Void)?
    var onPendingCountChanged: ((Int) -> Void)?
    var onNewReviewItemArrived: (() -> Void)?
    var onError: ((String) -> Void)?

    private var policyEngine = ProposalPolicyEngine()
    private let applyCoordinator = ProposalApplyCoordinator()
    private var isQuietMode: () -> Bool
    private var dirFD: Int32 = -1
    private var dispatchSource: DispatchSourceFileSystemObject?
    private var pollTask: Task<Void, Never>?
    private var queuedIDs: Set<String> = []
    private var processingIDs: Set<String> = []

    init(store: BinderStore, git: GitRepository, isQuietMode: @escaping () -> Bool) {
        self.store = store
        self.queue = ProposalQueue(proposalsURL: store.proposalsURL)
        self.applier = ProposalApplier(store: store, git: git)
        self.isQuietMode = isQuietMode
    }

    func start() {
        try? store.initializeIfNeeded()
        // Prune decided proposals older than 30 days on a background thread.
        let q = queue
        Task.detached(priority: .utility) {
            _ = q.pruneOldProposals(olderThanDays: 30)
        }

        startDirectoryWatcher()
        scanNow()

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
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
        syncActiveTrustGrants()
        let pendingRequests = (try? queue.listPendingRequests()) ?? []
        var sawNewReviewItem = false

        for req in pendingRequests {
            guard !queuedIDs.contains(req.id), !processingIDs.contains(req.id) else { continue }
            if processIncoming(req) {
                sawNewReviewItem = true
            }
        }

        let pendingIDSet = Set(pendingRequests.map(\.id))
        let beforeCount = pendingItems.count
        pendingItems.removeAll { !pendingIDSet.contains($0.id) }
        queuedIDs = Set(pendingItems.map(\.id))

        refreshAllRecordsAsync()

        if pendingItems.count != beforeCount || sawNewReviewItem {
            onPendingCountChanged?(pendingItems.count)
        }
        if sawNewReviewItem && !isQuietMode() {
            onNewReviewItemArrived?()
        }
    }

    func refreshAllRecordsAsync() {
        let q = queue
        Task.detached(priority: .utility) { [weak self] in
            let records = (try? q.listAllRecords(limit: 100)) ?? []
            await MainActor.run {
                self?.allRecords = records
            }
        }
    }

    func activeTrustGrants(forProject slug: String) -> [TrustGrant] {
        activeTrustGrants.filter { $0.project == slug }
    }

    func revokeTrust(id: String) {
        policyEngine.revokeTrust(id: id)
        syncActiveTrustGrants()
    }

    func revokeAllTrust(forProject slug: String? = nil) {
        policyEngine.revokeAllTrust(forProject: slug)
        syncActiveTrustGrants()
    }

    private func syncActiveTrustGrants(now: Date = Date()) {
        policyEngine.pruneExpiredTrust(now: now)
        let latest = policyEngine.activeTrustGrants(now: now)
        if latest != activeTrustGrants {
            activeTrustGrants = latest
        }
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

        if trustForOneHour {
            policyEngine.grantTrust(for: item.request, policy: item.policy)
            syncActiveTrustGrants()
        }

        pendingItems.remove(at: idx)
        queuedIDs.remove(id)
        processingIDs.insert(id)
        onPendingCountChanged?(pendingItems.count)

        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNote = (cleanNote?.isEmpty ?? true) ? nil : cleanNote
        let applierRef = applier
        let queueRef = queue
        let coordinatorRef = applyCoordinator

        Task.detached(priority: .userInitiated) { [weak self] in
            let result = await coordinatorRef.applyAndWrite(
                applier: applierRef,
                queue: queueRef,
                request: item.request,
                overrideOps: overrideOps,
                reviewerNote: finalNote,
                enforceDueGate: false
            )
            await MainActor.run {
                guard let self else { return }
                self.processingIDs.remove(id)
                if result.status == .applied {
                    self.policyEngine.recordApplied(item.request)
                    self.onStoreMutated?()
                } else if let err = result.error {
                    self.onError?("Proposal \(id) \(result.status.rawValue): \(err)")
                }
                self.refreshAllRecordsAsync()
            }
        }
    }

    /// Batch-approves all queued `.ask` proposals sequentially (never batches `.alwaysAsk`).
    func approveAllAsk(note: String? = nil) {
        let askItems = pendingItems.filter { $0.policy == .ask }
        guard !askItems.isEmpty else { return }
        let askIDs = Set(askItems.map(\.id))
        pendingItems.removeAll { askIDs.contains($0.id) }
        queuedIDs.subtract(askIDs)
        processingIDs.formUnion(askIDs)
        onPendingCountChanged?(pendingItems.count)

        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNote = (cleanNote?.isEmpty ?? true) ? nil : cleanNote
        let applierRef = applier
        let queueRef = queue
        let coordinatorRef = applyCoordinator

        Task.detached(priority: .userInitiated) { [weak self] in
            var appliedReqs: [ProposalRequest] = []
            var firstErr: String?
            for item in askItems {
                let result = await coordinatorRef.applyAndWrite(
                    applier: applierRef,
                    queue: queueRef,
                    request: item.request,
                    reviewerNote: finalNote
                )
                if result.status == .applied {
                    appliedReqs.append(item.request)
                } else if firstErr == nil, let err = result.error {
                    firstErr = "Proposal \(item.id) \(result.status.rawValue): \(err)"
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.processingIDs.subtract(askIDs)
                for req in appliedReqs {
                    self.policyEngine.recordApplied(req)
                }
                if !appliedReqs.isEmpty {
                    self.onStoreMutated?()
                }
                if let firstErr {
                    self.onError?(firstErr)
                }
                self.refreshAllRecordsAsync()
            }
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
        refreshAllRecordsAsync()
        onPendingCountChanged?(pendingItems.count)
    }

    func deferProposal(id: String) {
        let result = ProposalResult(
            id: id,
            status: .deferred,
            note: "Deferred for later review."
        )
        try? queue.writeResult(result)

        pendingItems.removeAll { $0.id == id }
        queuedIDs.remove(id)
        refreshAllRecordsAsync()
        onPendingCountChanged?(pendingItems.count)
    }

    /// Reopens a deferred proposal by deleting its `.deferred` result file first so `scanNow()`
    /// treats it as pending again instead of pruning it on the next tick.
    func reopenForReview(record: ProposalRecord) {
        guard !queuedIDs.contains(record.id) else {
            onNewReviewItemArrived?()
            return
        }
        if record.status == .deferred {
            try? queue.deleteResult(id: record.id)
        }
        guard let config = try? store.loadProjectConfig(slug: record.request.project) else {
            onError?("Project '\(record.request.project)' not found.")
            return
        }
        let preview: ProposalPreview
        do {
            preview = try applier.preview(record.request)
        } catch {
            onError?("Could not reopen proposal: \(error.localizedDescription)")
            return
        }
        if preview.isStale {
            try? queue.writeResult(ProposalResult(
                id: record.id,
                status: .stale,
                error: preview.staleReason,
                conflict: preview.conflict
            ))
            refreshAllRecordsAsync()
            onError?(preview.staleReason ?? "Proposal is now stale.")
            return
        }
        let basePolicy = PolicyEvaluator.effectivePolicy(for: record.request, policies: config.policies)
        let policy: PolicyLevel = preview.blockingDueItems.isEmpty ? basePolicy : .alwaysAsk
        pendingItems.insert(PendingProposalItem(request: record.request, policy: policy, preview: preview), at: 0)
        queuedIDs.insert(record.id)
        refreshAllRecordsAsync()
        onPendingCountChanged?(pendingItems.count)
        onNewReviewItemArrived?()
    }

    // MARK: - Policy Processing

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
                decidedAt: now,
                error: preview.staleReason,
                conflict: preview.conflict
            ))
            return false
        }

        if !preview.blockingDueItems.isEmpty && !req.allowOverdueWrite {
            let blocking = preview.blockingDueItems
            let versions = Dictionary(
                blocking.map { ($0.sectionSlug, $0.baseVersion) },
                uniquingKeysWith: { first, _ in first }
            )
            try? queue.writeResult(ProposalResult(
                id: req.id,
                status: .dueItemsBlocking,
                decidedAt: now,
                error: "Project '\(req.project)' has \(blocking.count) due/overdue deadline(s) blocking unrelated section writes. Resolve the due item(s) first or ask the user before setting allow_overdue_write: true.",
                sectionVersions: versions,
                blockingDueItems: blocking
            ))
            return false
        }

        let rawDecision = policyEngine.evaluate(request: req, policies: config.policies, now: now)
        let decision: PolicyDecision = preview.blockingDueItems.isEmpty ? rawDecision : .requireReview(.alwaysAsk)
        switch decision {
        case .autoApply:
            processingIDs.insert(req.id)
            let applierRef = applier
            let queueRef = queue
            let coordinatorRef = applyCoordinator
            Task.detached(priority: .userInitiated) { [weak self] in
                let result = await coordinatorRef.applyAndWrite(
                    applier: applierRef,
                    queue: queueRef,
                    request: req,
                    now: now
                )
                await MainActor.run {
                    guard let self else { return }
                    self.processingIDs.remove(req.id)
                    if result.status == .applied {
                        self.policyEngine.recordApplied(req, now: now)
                        self.onStoreMutated?()
                    } else if let err = result.error {
                        self.onError?("Auto-apply failed for \(req.id): \(err)")
                    }
                    self.refreshAllRecordsAsync()
                }
            }
            return false

        case .requireReview(let level):
            pendingItems.append(PendingProposalItem(request: req, policy: level, preview: preview))
            queuedIDs.insert(req.id)
            return true
        }
    }

    private func startDirectoryWatcher() {
        let path = store.proposalsURL.path
        dirFD = open(path, O_EVTONLY)
        guard dirFD >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD,
            eventMask: [.write, .rename, .extend],
            queue: DispatchQueue.main
        )
        source.setEventHandler { [weak self] in
            self?.scanNow()
        }
        source.resume()
        dispatchSource = source
    }
}
