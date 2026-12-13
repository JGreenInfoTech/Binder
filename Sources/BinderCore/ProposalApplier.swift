import Foundation

public struct DiffLine: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case context
        case added
        case removed
    }
    public let id: Int
    public let kind: Kind
    public let text: String

    public init(id: Int, kind: Kind, text: String) {
        self.id = id
        self.kind = kind
        self.text = text
    }
}

public struct OperationPreview: Sendable, Equatable, Identifiable {
    public let id: Int
    public let opName: String
    public let summary: String
    public let addedTokens: Int
    public let removedTokens: Int
    public let diffLines: [DiffLine]

    public init(
        id: Int,
        opName: String,
        summary: String,
        addedTokens: Int,
        removedTokens: Int,
        diffLines: [DiffLine]
    ) {
        self.id = id
        self.opName = opName
        self.summary = summary
        self.addedTokens = addedTokens
        self.removedTokens = removedTokens
        self.diffLines = diffLines
    }
}

public struct ProposalPreview: Sendable, Equatable {
    public let proposalID: String
    public let project: String
    public let operations: [OperationPreview]
    public let totalAddedTokens: Int
    public let totalRemovedTokens: Int
    public let isStale: Bool
    public let staleReason: String?

    public init(
        proposalID: String,
        project: String,
        operations: [OperationPreview],
        totalAddedTokens: Int,
        totalRemovedTokens: Int,
        isStale: Bool = false,
        staleReason: String? = nil
    ) {
        self.proposalID = proposalID
        self.project = project
        self.operations = operations
        self.totalAddedTokens = totalAddedTokens
        self.totalRemovedTokens = totalRemovedTokens
        self.isStale = isStale
        self.staleReason = staleReason
    }
}

/// Pre-flights, diffs, and atomically applies agent proposals against a `BinderStore`.
public struct ProposalApplier: Sendable {
    public static let expirationInterval: TimeInterval = 7 * 24 * 60 * 60 // 7 days

    public let store: BinderStore
    public let git: GitRepository

    public init(store: BinderStore, git: GitRepository? = nil) {
        self.store = store
        self.git = git ?? GitRepository(rootURL: store.rootURL)
    }

    public func isExpired(_ request: ProposalRequest, now: Date = Date()) -> Bool {
        now.timeIntervalSince(request.created) > Self.expirationInterval
    }

    /// Validates all operations against the current store and produces rendered diffs and token deltas.
    public func preview(_ request: ProposalRequest) throws -> ProposalPreview {
        let config = try store.loadProjectConfig(slug: request.project)
        var opPreviews: [OperationPreview] = []
        var totalAdded = 0
        var totalRemoved = 0

        for (index, op) in request.ops.enumerated() {
            switch op {
            case .addClip(let text, let source, let note):
                let tokens = store.estimator.estimate(text)
                totalAdded += tokens
                let lines = text.components(separatedBy: "\n").prefix(12).enumerated().map {
                    DiffLine(id: $0.offset, kind: .added, text: $0.element)
                }
                let srcLabel = source.map { " (\($0))" } ?? ""
                let noteLabel = note.map { " — \($0)" } ?? ""
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "Add clip to inbox\(srcLabel)\(noteLabel)",
                    addedTokens: tokens,
                    removedTokens: 0,
                    diffLines: lines
                ))

            case .fileClip(let clipID, let sectionSlug, _):
                let clip = try store.readClip(project: request.project, clipID: clipID)
                let section = try store.readSection(project: request.project, section: sectionSlug)
                let after = SectionOperations.appendClip(clip, to: section.content)
                let (added, removed, lines) = computeDiff(before: section.content, after: after)
                totalAdded += added
                totalRemoved += removed
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "File clip `\(clipID)` into \(section.title)",
                    addedTokens: added,
                    removedTokens: removed,
                    diffLines: lines
                ))

            case .archiveClips(let clipIDs):
                for clipID in clipIDs {
                    _ = try store.findClipURL(project: request.project, clipID: clipID, includeArchive: false)
                }
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "Archive \(clipIDs.count) clip(s): \(clipIDs.joined(separator: ", "))",
                    addedTokens: 0,
                    removedTokens: 0,
                    diffLines: []
                ))

            case .createSection(let title, let after):
                let slug = BinderUtilities.slugify(title)
                if config.sections.contains(where: { $0.slug == slug }) {
                    throw BinderError.sectionAlreadyExists(project: request.project, section: slug)
                }
                let afterLabel = after.map { " after `\($0)`" } ?? ""
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "Create section \"\(title)\"\(afterLabel)",
                    addedTokens: 3,
                    removedTokens: 0,
                    diffLines: [DiffLine(id: 0, kind: .added, text: "# \(title)")]
                ))
                totalAdded += 3

            case .updateSection(let sectionSlug, let baseVersion, let content, let edits):
                let current = try store.readSection(project: request.project, section: sectionSlug)
                guard current.baseVersion == baseVersion else {
                    return ProposalPreview(
                        proposalID: request.id,
                        project: request.project,
                        operations: opPreviews,
                        totalAddedTokens: totalAdded,
                        totalRemovedTokens: totalRemoved,
                        isStale: true,
                        staleReason: "Section '\(sectionSlug)' changed since read (expected \(baseVersion), actual \(current.baseVersion))"
                    )
                }
                let next: String
                if let content {
                    next = content
                } else if let edits {
                    next = try SectionOperations.applyEdits(edits, to: current.content, sectionSlug: sectionSlug)
                } else {
                    throw BinderError.invalidOperation("update_section requires 'content' or 'edits'")
                }
                let (added, removed, lines) = computeDiff(before: current.content, after: next)
                totalAdded += added
                totalRemoved += removed
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "Update section \(current.title)",
                    addedTokens: added,
                    removedTokens: removed,
                    diffLines: lines
                ))

            case .reorderSections(let order):
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "Reorder sections: \(order.joined(separator: " → "))",
                    addedTokens: 0,
                    removedTokens: 0,
                    diffLines: []
                ))

            case .delete(let target, let baseVersion):
                switch target {
                case .section(let sectionSlug):
                    let current = try store.readSection(project: request.project, section: sectionSlug)
                    if let baseVersion, current.baseVersion != baseVersion {
                        return ProposalPreview(
                            proposalID: request.id,
                            project: request.project,
                            operations: opPreviews,
                            totalAddedTokens: totalAdded,
                            totalRemovedTokens: totalRemoved,
                            isStale: true,
                            staleReason: "Section '\(sectionSlug)' changed since read (expected \(baseVersion), actual \(current.baseVersion))"
                        )
                    }
                    let removed = current.estimatedTokens
                    totalRemoved += removed
                    opPreviews.append(OperationPreview(
                        id: index,
                        opName: op.opName,
                        summary: "Delete section \(current.title)",
                        addedTokens: 0,
                        removedTokens: removed,
                        diffLines: current.content.components(separatedBy: "\n").prefix(10).enumerated().map {
                            DiffLine(id: $0.offset, kind: .removed, text: $0.element)
                        }
                    ))
                case .clip(let clipID):
                    let clip = try store.readClip(project: request.project, clipID: clipID)
                    totalRemoved += clip.tokens
                    opPreviews.append(OperationPreview(
                        id: index,
                        opName: op.opName,
                        summary: "Delete clip `\(clipID)`",
                        addedTokens: 0,
                        removedTokens: clip.tokens,
                        diffLines: clip.body.components(separatedBy: "\n").prefix(8).enumerated().map {
                            DiffLine(id: $0.offset, kind: .removed, text: $0.element)
                        }
                    ))
                }
            }
        }

        return ProposalPreview(
            proposalID: request.id,
            project: request.project,
            operations: opPreviews,
            totalAddedTokens: totalAdded,
            totalRemovedTokens: totalRemoved
        )
    }

    /// Validates all operations up front (all-or-nothing), writes changes, commits explicitly touched paths
    /// as one git commit, and updates the FTS5 index.
    public func apply(
        _ request: ProposalRequest,
        overrideOps: [ProposalOperation]? = nil,
        reviewerNote: String? = nil,
        now: Date = Date()
    ) -> ProposalResult {
        if isExpired(request, now: now) {
            return ProposalResult(
                id: request.id,
                status: .expired,
                note: "Proposal expired after 7 days without review.",
                decidedAt: now
            )
        }

        var effectiveRequest = request
        if let overrideOps {
            effectiveRequest.ops = overrideOps
        }

        // Pre-flight validation before mutating any file.
        do {
            let check = try preview(effectiveRequest)
            if check.isStale {
                return ProposalResult(
                    id: request.id,
                    status: .stale,
                    note: check.staleReason,
                    decidedAt: now,
                    error: check.staleReason
                )
            }
        } catch let err as BinderError {
            if case .staleVersion = err {
                return ProposalResult(id: request.id, status: .stale, note: err.localizedDescription, decidedAt: now, error: err.localizedDescription)
            }
            return ProposalResult(id: request.id, status: .failed, decidedAt: now, error: err.localizedDescription)
        } catch {
            return ProposalResult(id: request.id, status: .failed, decidedAt: now, error: error.localizedDescription)
        }

        // Execute operations and collect every touched path.
        var touchedPaths: [String] = []
        do {
            for op in effectiveRequest.ops {
                switch op {
                case .addClip(let text, let source, let note):
                    let (_, path) = try store.addTextClip(
                        project: effectiveRequest.project,
                        text: text,
                        sourceApp: effectiveRequest.agent,
                        sourceTitle: source,
                        note: note
                    )
                    touchedPaths.append(path)

                case .fileClip(let clipID, let sectionSlug, _):
                    let paths = try store.fileClip(
                        project: effectiveRequest.project,
                        clipID: clipID,
                        intoSection: sectionSlug
                    )
                    touchedPaths.append(contentsOf: paths)

                case .archiveClips(let clipIDs):
                    let paths = try store.archiveClips(
                        project: effectiveRequest.project,
                        clipIDs: clipIDs
                    )
                    touchedPaths.append(contentsOf: paths)

                case .createSection(let title, let after):
                    let (_, paths) = try store.createSection(
                        project: effectiveRequest.project,
                        title: title,
                        after: after
                    )
                    touchedPaths.append(contentsOf: paths)

                case .updateSection(let sectionSlug, let baseVersion, let content, let edits):
                    let path = try store.updateSection(
                        project: effectiveRequest.project,
                        section: sectionSlug,
                        baseVersion: baseVersion,
                        newContent: content,
                        edits: edits
                    )
                    touchedPaths.append(path)

                case .reorderSections(let order):
                    let path = try store.reorderSections(
                        project: effectiveRequest.project,
                        order: order
                    )
                    touchedPaths.append(path)

                case .delete(let target, let baseVersion):
                    switch target {
                    case .section(let sectionSlug):
                        let current = try store.readSection(project: effectiveRequest.project, section: sectionSlug)
                        let paths = try store.deleteSection(
                            project: effectiveRequest.project,
                            section: sectionSlug,
                            baseVersion: baseVersion ?? current.baseVersion
                        )
                        touchedPaths.append(contentsOf: paths)
                    case .clip(let clipID):
                        let paths = try store.deleteClip(
                            project: effectiveRequest.project,
                            clipID: clipID
                        )
                        touchedPaths.append(contentsOf: paths)
                    }
                }
            }

            let commitHash = try git.commit(
                paths: touchedPaths,
                actor: effectiveRequest.agent,
                reason: effectiveRequest.reason
            )

            // Refresh FTS5 search index asynchronously/best-effort.
            try? SQLiteSearchIndex(dbURL: store.indexSQLiteURL).rebuild(from: store)

            return ProposalResult(
                id: request.id,
                status: .applied,
                note: reviewerNote,
                commitHash: commitHash,
                decidedAt: now
            )
        } catch {
            return ProposalResult(
                id: request.id,
                status: .failed,
                decidedAt: now,
                error: error.localizedDescription
            )
        }
    }

    private func computeDiff(before: String, after: String) -> (addedTokens: Int, removedTokens: Int, lines: [DiffLine]) {
        let oldLines = before.components(separatedBy: "\n")
        let newLines = after.components(separatedBy: "\n")
        let diff = newLines.difference(from: oldLines)

        var removedIndices = Set<Int>()
        var insertedIndices = Set<Int>()
        var removedText: [String] = []
        var addedText: [String] = []

        for change in diff {
            switch change {
            case .remove(let offset, let element, _):
                removedIndices.insert(offset)
                removedText.append(element)
            case .insert(let offset, let element, _):
                insertedIndices.insert(offset)
                addedText.append(element)
            }
        }

        var lines: [DiffLine] = []
        var nextID = 0
        for (idx, line) in oldLines.enumerated() where removedIndices.contains(idx) {
            lines.append(DiffLine(id: nextID, kind: .removed, text: line))
            nextID += 1
        }
        for (idx, line) in newLines.enumerated() where insertedIndices.contains(idx) {
            lines.append(DiffLine(id: nextID, kind: .added, text: line))
            nextID += 1
        }

        let addedTokens = store.estimator.estimate(addedText.joined(separator: "\n"))
        let removedTokens = store.estimator.estimate(removedText.joined(separator: "\n"))
        return (addedTokens, removedTokens, Array(lines.prefix(40)))
    }
}
