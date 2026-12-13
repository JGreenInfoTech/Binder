import Foundation

public struct DiffLine: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case context
        case added
        case removed
        case separator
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
    /// Full contextual diff lines (never silently dropped; the UI decides how many to show before "Expand full diff").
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

/// Pre-flights, diffs, and truly atomically applies agent proposals against a `BinderStore`.
/// Simulates all operations in-memory sequentially so dependent multi-op proposals succeed
/// and conflicting/invalid proposals fail before touching disk.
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

    private struct PlannedPlan {
        let preview: ProposalPreview
        let configChanged: Bool
        let finalConfig: ProjectConfig
        let sectionsToWrite: [String: String]
        let sectionsToDelete: Set<String>
        let newInboxClips: [Clip]
        let clipsToArchive: [String: URL]   // clipID -> original inbox URL
        let clipsToDelete: [String: (url: URL, inArchive: Bool)]
    }

    /// Simulates all operations sequentially against an in-memory working copy of the project.
    private func simulate(_ request: ProposalRequest) throws -> PlannedPlan {
        try BinderUtilities.validateIdentifier(request.project, kind: "project")
        var workingConfig = try store.loadProjectConfig(slug: request.project)
        var configChanged = false

        var workingSections: [String: String] = [:]
        var sectionVersions: [String: String] = [:]
        for def in workingConfig.sections {
            let sec = try store.readSection(project: request.project, section: def.slug)
            workingSections[def.slug] = sec.content
            sectionVersions[def.slug] = sec.baseVersion
        }

        // Load inbox & archive clip maps
        var inboxClips: [String: (clip: Clip, url: URL)] = [:]
        var archiveClips: [String: (clip: Clip, url: URL)] = [:]
        let fm = FileManager.default
        if let urls = try? fm.contentsOfDirectory(at: store.inboxURL(for: request.project), includingPropertiesForKeys: nil) {
            for url in urls where url.pathExtension == "md" {
                if let text = try? String(contentsOf: url, encoding: .utf8),
                   let clip = try? Clip.parse(from: text) {
                    inboxClips[clip.id] = (clip, url)
                }
            }
        }
        if let urls = try? fm.contentsOfDirectory(at: store.archiveURL(for: request.project), includingPropertiesForKeys: nil) {
            for url in urls where url.pathExtension == "md" {
                if let text = try? String(contentsOf: url, encoding: .utf8),
                   let clip = try? Clip.parse(from: text) {
                    archiveClips[clip.id] = (clip, url)
                }
            }
        }

        var sectionsToWrite: [String: String] = [:]
        var sectionsToDelete: Set<String> = []
        var newInboxClips: [Clip] = []
        var clipsToArchive: [String: URL] = [:]
        var clipsToDelete: [String: (url: URL, inArchive: Bool)] = [:]

        var opPreviews: [OperationPreview] = []
        var totalAdded = 0
        var totalRemoved = 0

        for (index, op) in request.ops.enumerated() {
            switch op {
            case .addClip(let text, let source, let note):
                let tokens = store.estimator.estimate(text)
                let newID = store.generateUniqueClipID(project: request.project, avoiding: Set(inboxClips.keys).union(archiveClips.keys).union(newInboxClips.map(\.id)))
                let clip = Clip(
                    id: newID,
                    captured: Date(),
                    sourceApp: request.agent,
                    sourceTitle: source,
                    sourceURL: nil,
                    kind: .text,
                    file: nil,
                    tokens: tokens,
                    tokensExact: false,
                    note: note,
                    body: text
                )
                newInboxClips.append(clip)
                totalAdded += tokens
                let lines = text.components(separatedBy: "\n").enumerated().map {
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

            case .fileClip(let clipID, let sectionSlug, let position):
                try BinderUtilities.validateIdentifier(clipID, kind: "clip")
                try BinderUtilities.validateIdentifier(sectionSlug, kind: "section")
                guard let entry = inboxClips[clipID] else {
                    throw BinderError.clipNotFound(project: request.project, clipID: clipID)
                }
                guard let currentContent = workingSections[sectionSlug],
                      let def = workingConfig.sections.first(where: { $0.slug == sectionSlug }) else {
                    throw BinderError.sectionNotFound(project: request.project, section: sectionSlug)
                }
                let nextContent = SectionOperations.appendClip(entry.clip, to: currentContent, position: position)
                workingSections[sectionSlug] = nextContent
                sectionVersions[sectionSlug] = BinderUtilities.versionHash(for: nextContent)
                sectionsToWrite[sectionSlug] = nextContent
                sectionsToDelete.remove(sectionSlug)

                inboxClips.removeValue(forKey: clipID)
                archiveClips[clipID] = entry
                clipsToArchive[clipID] = entry.url

                let (added, removed, lines) = computeContextualDiff(before: currentContent, after: nextContent)
                totalAdded += added
                totalRemoved += removed
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "File clip `\(clipID)` into \(def.title)",
                    addedTokens: added,
                    removedTokens: removed,
                    diffLines: lines
                ))

            case .archiveClips(let clipIDs):
                for clipID in clipIDs {
                    try BinderUtilities.validateIdentifier(clipID, kind: "clip")
                    guard let entry = inboxClips[clipID] else {
                        throw BinderError.clipNotFound(project: request.project, clipID: clipID)
                    }
                    inboxClips.removeValue(forKey: clipID)
                    archiveClips[clipID] = entry
                    clipsToArchive[clipID] = entry.url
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
                try BinderUtilities.validateIdentifier(slug, kind: "section")
                if workingConfig.sections.contains(where: { $0.slug == slug }) {
                    throw BinderError.sectionAlreadyExists(project: request.project, section: slug)
                }
                let def = SectionDefinition(slug: slug, title: title)
                if let after, let idx = workingConfig.sections.firstIndex(where: { $0.slug == after }) {
                    workingConfig.sections.insert(def, at: workingConfig.sections.index(after: idx))
                } else {
                    workingConfig.sections.append(def)
                }
                configChanged = true
                let initialContent = "# \(title)\n"
                workingSections[slug] = initialContent
                sectionVersions[slug] = BinderUtilities.versionHash(for: initialContent)
                sectionsToWrite[slug] = initialContent
                sectionsToDelete.remove(slug)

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
                try BinderUtilities.validateIdentifier(sectionSlug, kind: "section")
                guard let currentContent = workingSections[sectionSlug],
                      let currentVersion = sectionVersions[sectionSlug],
                      let def = workingConfig.sections.first(where: { $0.slug == sectionSlug }) else {
                    throw BinderError.sectionNotFound(project: request.project, section: sectionSlug)
                }
                // Allow matching either current version OR empty baseVersion when updating a section created earlier in the same proposal.
                let createdInSameProposal = sectionsToWrite[sectionSlug] != nil && currentContent == "# \(def.title)\n"
                if currentVersion != baseVersion && !(createdInSameProposal && baseVersion.isEmpty) {
                    let preview = ProposalPreview(
                        proposalID: request.id,
                        project: request.project,
                        operations: opPreviews,
                        totalAddedTokens: totalAdded,
                        totalRemovedTokens: totalRemoved,
                        isStale: true,
                        staleReason: "Section '\(sectionSlug)' changed since read (expected \(baseVersion), actual \(currentVersion))"
                    )
                    return PlannedPlan(
                        preview: preview,
                        configChanged: false,
                        finalConfig: workingConfig,
                        sectionsToWrite: [:],
                        sectionsToDelete: [],
                        newInboxClips: [],
                        clipsToArchive: [:],
                        clipsToDelete: [:]
                    )
                }

                let nextContent: String
                if let content {
                    nextContent = content
                } else if let edits {
                    nextContent = try SectionOperations.applyEdits(edits, to: currentContent, sectionSlug: sectionSlug)
                } else {
                    throw BinderError.invalidOperation("update_section requires 'content' or 'edits'")
                }

                workingSections[sectionSlug] = nextContent
                sectionVersions[sectionSlug] = BinderUtilities.versionHash(for: nextContent)
                sectionsToWrite[sectionSlug] = nextContent
                sectionsToDelete.remove(sectionSlug)

                let (added, removed, lines) = computeContextualDiff(before: currentContent, after: nextContent)
                totalAdded += added
                totalRemoved += removed
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "Update section \(def.title)",
                    addedTokens: added,
                    removedTokens: removed,
                    diffLines: lines
                ))

            case .reorderSections(let order):
                let bySlug = Dictionary(uniqueKeysWithValues: workingConfig.sections.map { ($0.slug, $0) })
                var reordered: [SectionDefinition] = []
                for s in order {
                    if let def = bySlug[s] {
                        reordered.append(def)
                    }
                }
                let orderedSet = Set(reordered.map(\.slug))
                for def in workingConfig.sections where !orderedSet.contains(def.slug) {
                    reordered.append(def)
                }
                workingConfig.sections = reordered
                configChanged = true
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "Reorder sections: \(reordered.map(\.slug).joined(separator: " → "))",
                    addedTokens: 0,
                    removedTokens: 0,
                    diffLines: []
                ))

            case .delete(let target, let baseVersion):
                switch target {
                case .section(let sectionSlug):
                    try BinderUtilities.validateIdentifier(sectionSlug, kind: "section")
                    guard let currentContent = workingSections[sectionSlug],
                          let currentVersion = sectionVersions[sectionSlug],
                          let def = workingConfig.sections.first(where: { $0.slug == sectionSlug }) else {
                        throw BinderError.sectionNotFound(project: request.project, section: sectionSlug)
                    }
                    if let baseVersion, currentVersion != baseVersion {
                        let preview = ProposalPreview(
                            proposalID: request.id,
                            project: request.project,
                            operations: opPreviews,
                            totalAddedTokens: totalAdded,
                            totalRemovedTokens: totalRemoved,
                            isStale: true,
                            staleReason: "Section '\(sectionSlug)' changed since read (expected \(baseVersion), actual \(currentVersion))"
                        )
                        return PlannedPlan(
                            preview: preview,
                            configChanged: false,
                            finalConfig: workingConfig,
                            sectionsToWrite: [:],
                            sectionsToDelete: [],
                            newInboxClips: [],
                            clipsToArchive: [:],
                            clipsToDelete: [:]
                        )
                    }
                    workingConfig.sections.removeAll { $0.slug == sectionSlug }
                    configChanged = true
                    workingSections.removeValue(forKey: sectionSlug)
                    sectionVersions.removeValue(forKey: sectionSlug)
                    sectionsToWrite.removeValue(forKey: sectionSlug)
                    sectionsToDelete.insert(sectionSlug)

                    let removed = store.estimator.estimate(currentContent)
                    totalRemoved += removed
                    opPreviews.append(OperationPreview(
                        id: index,
                        opName: op.opName,
                        summary: "Delete section \(def.title)",
                        addedTokens: 0,
                        removedTokens: removed,
                        diffLines: currentContent.components(separatedBy: "\n").enumerated().map {
                            DiffLine(id: $0.offset, kind: .removed, text: $0.element)
                        }
                    ))

                case .clip(let clipID):
                    try BinderUtilities.validateIdentifier(clipID, kind: "clip")
                    if let entry = inboxClips.removeValue(forKey: clipID) {
                        clipsToArchive.removeValue(forKey: clipID)
                        clipsToDelete[clipID] = (entry.url, false)
                        totalRemoved += entry.clip.tokens
                        opPreviews.append(OperationPreview(
                            id: index,
                            opName: op.opName,
                            summary: "Delete inbox clip `\(clipID)`",
                            addedTokens: 0,
                            removedTokens: entry.clip.tokens,
                            diffLines: entry.clip.body.components(separatedBy: "\n").enumerated().map {
                                DiffLine(id: $0.offset, kind: .removed, text: $0.element)
                            }
                        ))
                    } else if let entry = archiveClips.removeValue(forKey: clipID) {
                        clipsToArchive.removeValue(forKey: clipID)
                        clipsToDelete[clipID] = (entry.url, true)
                        totalRemoved += entry.clip.tokens
                        opPreviews.append(OperationPreview(
                            id: index,
                            opName: op.opName,
                            summary: "Delete archived clip `\(clipID)`",
                            addedTokens: 0,
                            removedTokens: entry.clip.tokens,
                            diffLines: entry.clip.body.components(separatedBy: "\n").enumerated().map {
                                DiffLine(id: $0.offset, kind: .removed, text: $0.element)
                            }
                        ))
                    } else {
                        throw BinderError.clipNotFound(project: request.project, clipID: clipID)
                    }
                }
            }
        }

        let preview = ProposalPreview(
            proposalID: request.id,
            project: request.project,
            operations: opPreviews,
            totalAddedTokens: totalAdded,
            totalRemovedTokens: totalRemoved
        )
        return PlannedPlan(
            preview: preview,
            configChanged: configChanged,
            finalConfig: workingConfig,
            sectionsToWrite: sectionsToWrite,
            sectionsToDelete: sectionsToDelete,
            newInboxClips: newInboxClips,
            clipsToArchive: clipsToArchive,
            clipsToDelete: clipsToDelete
        )
    }

    public func preview(_ request: ProposalRequest) throws -> ProposalPreview {
        try simulate(request).preview
    }

    /// Truly atomic all-or-nothing application: validates the full op sequence in-memory first,
    /// snapshots touched files for rollback on I/O error, writes changes, commits explicitly touched paths
    /// as one git commit, and updates the FTS5 search index.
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

        let plan: PlannedPlan
        do {
            plan = try simulate(effectiveRequest)
        } catch let err as BinderError {
            if case .staleVersion = err {
                return ProposalResult(id: request.id, status: .stale, note: err.localizedDescription, decidedAt: now, error: err.localizedDescription)
            }
            return ProposalResult(id: request.id, status: .failed, decidedAt: now, error: err.localizedDescription)
        } catch {
            return ProposalResult(id: request.id, status: .failed, decidedAt: now, error: error.localizedDescription)
        }

        if plan.preview.isStale {
            return ProposalResult(
                id: request.id,
                status: .stale,
                note: plan.preview.staleReason,
                decidedAt: now,
                error: plan.preview.staleReason
            )
        }

        // Snapshot existing files we are about to overwrite or delete so any unexpected I/O failure rolls back cleanly.
        let slug = effectiveRequest.project
        let fm = FileManager.default
        var backups: [URL: Data?] = [:] // nil means file did not exist prior to apply

        func snapshot(_ url: URL) {
            guard backups[url] == nil else { return }
            backups[url] = fm.fileExists(atPath: url.path) ? (try? Data(contentsOf: url)) : nil
        }

        var touchedPaths: [String] = []
        do {
            if plan.configChanged {
                let cfgURL = store.projectConfigURL(for: slug)
                snapshot(cfgURL)
                let yaml = try plan.finalConfig.encodeToYAML()
                try BinderUtilities.writeAtomically(Data(yaml.utf8), to: cfgURL)
                touchedPaths.append("\(slug)/project.yaml")
            }

            for (secSlug, content) in plan.sectionsToWrite {
                let secURL = store.sectionFileURL(project: slug, section: secSlug)
                snapshot(secURL)
                try BinderUtilities.writeAtomically(Data(content.utf8), to: secURL)
                touchedPaths.append("\(slug)/sections/\(secSlug).md")
            }

            for secSlug in plan.sectionsToDelete {
                let secURL = store.sectionFileURL(project: slug, section: secSlug)
                snapshot(secURL)
                if fm.fileExists(atPath: secURL.path) {
                    try fm.removeItem(at: secURL)
                }
                touchedPaths.append("\(slug)/sections/\(secSlug).md")
            }

            for clip in plan.newInboxClips {
                let dest = store.inboxURL(for: slug).appendingPathComponent(clip.filename)
                snapshot(dest)
                let serialized = try clip.serialize()
                try BinderUtilities.writeAtomically(Data(serialized.utf8), to: dest)
                touchedPaths.append("\(slug)/inbox/\(clip.filename)")
            }

            try fm.createDirectory(at: store.archiveURL(for: slug), withIntermediateDirectories: true)
            for (_, srcURL) in plan.clipsToArchive {
                let destURL = store.archiveURL(for: slug).appendingPathComponent(srcURL.lastPathComponent)
                snapshot(srcURL)
                snapshot(destURL)
                try fm.moveItem(at: srcURL, to: destURL)
                touchedPaths.append("\(slug)/inbox/\(srcURL.lastPathComponent)")
                touchedPaths.append("\(slug)/archive/\(srcURL.lastPathComponent)")
            }

            for (_, info) in plan.clipsToDelete {
                snapshot(info.url)
                if fm.fileExists(atPath: info.url.path) {
                    try fm.removeItem(at: info.url)
                }
                let folder = info.inArchive ? "archive" : "inbox"
                touchedPaths.append("\(slug)/\(folder)/\(info.url.lastPathComponent)")
            }

            let commitHash = try git.commit(
                paths: touchedPaths,
                actor: effectiveRequest.agent,
                reason: effectiveRequest.reason
            )

            // Keep FTS5 search index fresh.
            try? SQLiteSearchIndex(dbURL: store.indexSQLiteURL).rebuild(from: store)

            return ProposalResult(
                id: request.id,
                status: .applied,
                note: reviewerNote,
                commitHash: commitHash,
                decidedAt: now
            )
        } catch {
            // Roll back all mutated files on error.
            for (url, originalData) in backups {
                if let data = originalData {
                    try? BinderUtilities.writeAtomically(data, to: url)
                } else {
                    try? fm.removeItem(at: url)
                }
            }
            return ProposalResult(
                id: request.id,
                status: .failed,
                decidedAt: now,
                error: error.localizedDescription
            )
        }
    }

    /// Computes unified-style contextual diff hunks (with 2 surrounding context lines)
    /// without silently truncating lines.
    private func computeContextualDiff(before: String, after: String, contextRadius: Int = 2) -> (addedTokens: Int, removedTokens: Int, lines: [DiffLine]) {
        let oldLines = before.components(separatedBy: "\n")
        let newLines = after.components(separatedBy: "\n")
        let diff = newLines.difference(from: oldLines)

        var removedOffsets = Set<Int>()
        var insertedOffsets = Set<Int>()
        var removedText: [String] = []
        var addedText: [String] = []

        for change in diff {
            switch change {
            case .remove(let offset, let element, _):
                removedOffsets.insert(offset)
                removedText.append(element)
            case .insert(let offset, let element, _):
                insertedOffsets.insert(offset)
                addedText.append(element)
            }
        }

        // Build aligned unified line stream
        var aligned: [(kind: DiffLine.Kind, text: String)] = []
        var oi = 0
        var ni = 0
        while oi < oldLines.count || ni < newLines.count {
            if oi < oldLines.count && removedOffsets.contains(oi) {
                aligned.append((.removed, oldLines[oi]))
                oi += 1
            } else if ni < newLines.count && insertedOffsets.contains(ni) {
                aligned.append((.added, newLines[ni]))
                ni += 1
            } else if oi < oldLines.count && ni < newLines.count {
                aligned.append((.context, newLines[ni]))
                oi += 1
                ni += 1
            } else if oi < oldLines.count {
                aligned.append((.removed, oldLines[oi]))
                oi += 1
            } else {
                aligned.append((.added, newLines[ni]))
                ni += 1
            }
        }

        // Keep only lines within `contextRadius` of any changed line.
        var keep = Array(repeating: false, count: aligned.count)
        for idx in aligned.indices where aligned[idx].kind != .context {
            let lo = max(0, idx - contextRadius)
            let hi = min(aligned.count - 1, idx + contextRadius)
            for j in lo...hi { keep[j] = true }
        }

        var result: [DiffLine] = []
        var nextID = 0
        var lastKept = -1
        for idx in aligned.indices where keep[idx] {
            if lastKept >= 0 && idx > lastKept + 1 {
                result.append(DiffLine(id: nextID, kind: .separator, text: "⋯"))
                nextID += 1
            }
            result.append(DiffLine(id: nextID, kind: aligned[idx].kind, text: aligned[idx].text))
            nextID += 1
            lastKept = idx
        }

        let addedTokens = store.estimator.estimate(addedText.joined(separator: "\n"))
        let removedTokens = store.estimator.estimate(removedText.joined(separator: "\n"))
        return (addedTokens, removedTokens, result)
    }
}
