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
    public let conflict: StaleConflictInfo?
    public let secretFindings: [SecretFinding]
    public let blockingDueItems: [DueReminderItem]

    public var isBlockedByDueItems: Bool {
        !blockingDueItems.isEmpty
    }

    public init(
        proposalID: String,
        project: String,
        operations: [OperationPreview],
        totalAddedTokens: Int,
        totalRemovedTokens: Int,
        isStale: Bool = false,
        staleReason: String? = nil,
        conflict: StaleConflictInfo? = nil,
        secretFindings: [SecretFinding] = [],
        blockingDueItems: [DueReminderItem] = []
    ) {
        self.proposalID = proposalID
        self.project = project
        self.operations = operations
        self.totalAddedTokens = totalAddedTokens
        self.totalRemovedTokens = totalRemovedTokens
        self.isStale = isStale
        self.staleReason = staleReason
        self.conflict = conflict
        self.secretFindings = secretFindings
        self.blockingDueItems = blockingDueItems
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
        let createdSections: [CreatedSectionInfo]
        let newInboxClips: [Clip]
        let clipsToArchive: [String: URL]   // clipID -> original inbox URL
        let clipsToDelete: [String: (url: URL, inArchive: Bool)]
        let managedFilesToDelete: [URL]
    }

    /// Simulates all operations sequentially against an in-memory working copy of the project.
    private func simulate(
        _ request: ProposalRequest,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> PlannedPlan {
        try BinderUtilities.validateIdentifier(request.project, kind: "project")
        let initialConfig = try store.loadProjectConfig(slug: request.project)
        var workingConfig = initialConfig
        var configChanged = false

        var initialSections: [String: SectionContent] = [:]
        var workingSections: [String: String] = [:]
        var sectionVersions: [String: String] = [:]
        for def in workingConfig.sections {
            let sec = try store.readSection(project: request.project, section: def.slug)
            initialSections[def.slug] = sec
            workingSections[def.slug] = sec.content
            sectionVersions[def.slug] = sec.baseVersion
        }

        let hasGatedSectionWrite = request.ops.contains(where: \.isGatedSectionWrite)
        let initialBlockingDueItems: [DueReminderItem] = hasGatedSectionWrite
            ? ContextPackBuilder.scanDueReminders(
                config: initialConfig,
                sections: initialSections,
                referenceDate: now,
                lookaheadDays: 0,
                timeZone: timeZone
            ).filter(\.isBlocking)
            : []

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
        var createdSectionSlugs: [String] = []
        var mutatedSectionSlugs: Set<String> = []
        var newInboxClips: [Clip] = []
        var clipsToArchive: [String: URL] = [:]
        var clipsToDelete: [String: (url: URL, inArchive: Bool)] = [:]
        var managedFilesToDelete: [URL] = []

        let secretFindings = SecretScanner.scanRequest(request)
        var opPreviews: [OperationPreview] = []
        var totalAdded = 0
        var totalRemoved = 0

        for (index, op) in request.ops.enumerated() {
            switch op {
            case .addClip(let text, let source, let note):
                let tokens = store.estimator.estimate(text)
                let newID = store.generateUniqueClipID(project: request.project, avoiding: Set(inboxClips.keys).union(archiveClips.keys).union(newInboxClips.map(\.id)))
                let parsedURL = BinderUtilities.parseWebURL(source)
                let sourceTitle = parsedURL == nil ? source : nil
                let clip = Clip(
                    id: newID,
                    captured: Date(),
                    sourceApp: request.agent,
                    sourceTitle: sourceTitle,
                    sourceURL: parsedURL,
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

            case .createSection(let title, let after, let style, let purpose, let content):
                let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedTitle.isEmpty else {
                    throw BinderError.invalidOperation("create_section requires a non-empty 'title'")
                }
                let slug = BinderUtilities.slugify(trimmedTitle)
                try BinderUtilities.validateIdentifier(slug, kind: "section")
                if workingConfig.sections.contains(where: { $0.slug == slug }) {
                    throw BinderError.sectionAlreadyExists(project: request.project, section: slug)
                }
                let effectiveStyle = (style == .log) ? SectionStyle.log : nil
                let def = SectionDefinition(slug: slug, title: trimmedTitle, style: effectiveStyle, purpose: purpose)
                if let after, !after.isEmpty {
                    guard let idx = workingConfig.sections.firstIndex(where: { $0.slug == after }) else {
                        let available = workingConfig.sections.map(\.slug).joined(separator: ", ")
                        throw BinderError.invalidOperation("Unknown 'after' section '\(after)' in create_section. Available: \(available)")
                    }
                    workingConfig.sections.insert(def, at: workingConfig.sections.index(after: idx))
                } else {
                    workingConfig.sections.append(def)
                }
                configChanged = true
                let initialContent = content ?? "# \(trimmedTitle)\n"
                workingSections[slug] = initialContent
                sectionVersions[slug] = BinderUtilities.versionHash(for: initialContent)
                sectionsToWrite[slug] = initialContent
                sectionsToDelete.remove(slug)
                createdSectionSlugs.append(slug)

                let afterLabel = after.map { " after `\($0)`" } ?? ""
                let addedTokens = store.estimator.estimate(initialContent)
                let previewLines = initialContent.components(separatedBy: "\n").enumerated().map {
                    DiffLine(id: $0.offset, kind: .added, text: $0.element)
                }
                opPreviews.append(OperationPreview(
                    id: index,
                    opName: op.opName,
                    summary: "Create section \"\(trimmedTitle)\"\(afterLabel)",
                    addedTokens: addedTokens,
                    removedTokens: 0,
                    diffLines: previewLines
                ))
                totalAdded += addedTokens

            case .updateSection(let sectionSlug, let baseVersion, let content, let edits, let prependAfterTitle, let append, let insertUnderHeading, let allowRebase):
                try BinderUtilities.validateIdentifier(sectionSlug, kind: "section")
                guard let currentContent = workingSections[sectionSlug],
                      let currentVersion = sectionVersions[sectionSlug],
                      let def = workingConfig.sections.first(where: { $0.slug == sectionSlug }) else {
                    throw BinderError.sectionNotFound(project: request.project, section: sectionSlug)
                }
                // Allow matching either current version, empty baseVersion when updating a section created earlier in the same proposal,
                // or opt-in safe rebase for additive / non-overlapping surgical edits against external changes.
                let createdInSameProposal = createdSectionSlugs.contains(sectionSlug) && sectionsToWrite[sectionSlug] != nil
                if currentVersion != baseVersion && !(createdInSameProposal && baseVersion.isEmpty) {
                    let isAdditive: Bool
                    if prependAfterTitle != nil || append != nil {
                        isAdditive = true
                    } else if let insertUnderHeading {
                        isAdditive = (try? SectionOperations.insertUnderHeading(
                            insertUnderHeading,
                            in: currentContent,
                            sectionSlug: sectionSlug
                        )) != nil
                    } else {
                        isAdditive = false
                    }
                    let isSafeSurgical = (edits != nil && SectionOperations.canCleanlyRebaseEdits(edits!, onto: currentContent))
                    let canRebase = (allowRebase == true)
                        && !mutatedSectionSlugs.contains(sectionSlug)
                        && (isAdditive || isSafeSurgical)

                    if !canRebase {
                        let conflict = StaleConflictInfo(
                            section: sectionSlug,
                            expectedBaseVersion: baseVersion,
                            currentBaseVersion: currentVersion,
                            currentContent: currentContent
                        )
                        let preview = ProposalPreview(
                            proposalID: request.id,
                            project: request.project,
                            operations: opPreviews,
                            totalAddedTokens: totalAdded,
                            totalRemovedTokens: totalRemoved,
                            isStale: true,
                            staleReason: "Section '\(sectionSlug)' changed since read (expected \(baseVersion), actual \(currentVersion))",
                            conflict: conflict,
                            secretFindings: secretFindings,
                            blockingDueItems: initialBlockingDueItems
                        )
                        return PlannedPlan(
                            preview: preview,
                            configChanged: false,
                            finalConfig: workingConfig,
                            sectionsToWrite: [:],
                            sectionsToDelete: [],
                            createdSections: [],
                            newInboxClips: [],
                            clipsToArchive: [:],
                            clipsToDelete: [:],
                            managedFilesToDelete: []
                        )
                    }
                }

                let nextContent: String
                if let content {
                    nextContent = content
                } else if let edits {
                    nextContent = try SectionOperations.applyEdits(edits, to: currentContent, sectionSlug: sectionSlug)
                } else if let prependAfterTitle {
                    nextContent = SectionOperations.prependAfterTitle(prependAfterTitle, to: currentContent)
                } else if let append {
                    nextContent = SectionOperations.appendMarkdown(append, to: currentContent)
                } else if let insertUnderHeading {
                    nextContent = try SectionOperations.insertUnderHeading(insertUnderHeading, in: currentContent, sectionSlug: sectionSlug)
                } else {
                    throw BinderError.invalidOperation("update_section requires one of 'content', 'edits', 'prepend_after_title', 'append', or 'insert_under_heading'")
                }

                workingSections[sectionSlug] = nextContent
                sectionVersions[sectionSlug] = BinderUtilities.versionHash(for: nextContent)
                sectionsToWrite[sectionSlug] = nextContent
                sectionsToDelete.remove(sectionSlug)
                mutatedSectionSlugs.insert(sectionSlug)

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
                let unknown = order.filter { bySlug[$0] == nil }
                guard unknown.isEmpty else {
                    let available = workingConfig.sections.map(\.slug).joined(separator: ", ")
                    throw BinderError.invalidOperation("Unknown section(s) in reorder_sections: \(unknown.joined(separator: ", ")). Available: \(available)")
                }
                var seen = Set<String>()
                var reordered: [SectionDefinition] = []
                for s in order where seen.insert(s).inserted {
                    if let def = bySlug[s] {
                        reordered.append(def)
                    }
                }
                for def in workingConfig.sections where !seen.contains(def.slug) {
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

            case .setPreset(let rawName, let budgetTokens, let include, let whenToUse, let isDelete):
                let presetName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !presetName.isEmpty else {
                    throw BinderError.invalidOperation("set_preset requires a non-empty 'name'")
                }
                if isDelete == true {
                    guard let removed = workingConfig.contextPresets.removeValue(forKey: presetName) else {
                        throw BinderError.invalidOperation("Context preset '\(presetName)' not found")
                    }
                    configChanged = true
                    let removedSummary = formatPresetDiffSummary(name: presetName, recipe: removed)
                    opPreviews.append(OperationPreview(
                        id: index,
                        opName: op.opName,
                        summary: "Delete context preset \"\(presetName)\"",
                        addedTokens: 0,
                        removedTokens: 0,
                        diffLines: removedSummary.enumerated().map { DiffLine(id: $0.offset, kind: .removed, text: $0.element) }
                    ))
                } else {
                    let existing = workingConfig.contextPresets[presetName]
                    let resolvedBudget = budgetTokens ?? existing?.budget ?? workingConfig.contextPack.budget
                    guard resolvedBudget >= 100 else {
                        throw BinderError.invalidOperation("set_preset 'budget_tokens' must be at least 100 (got \(resolvedBudget))")
                    }
                    let resolvedInclude = include ?? existing?.include ?? workingConfig.contextPack.include
                    let validSlugs = Set(workingConfig.sections.map(\.slug))
                    for rawSpec in resolvedInclude {
                        let parsed = ContextPackInclude.parse(rawSpec)
                        guard parsed.isWildcard || validSlugs.contains(parsed.slug) else {
                            let available = workingConfig.sections.map(\.slug).joined(separator: ", ")
                            throw BinderError.invalidOperation("Unknown section '\(parsed.slug)' in set_preset include. Available: \(available)")
                        }
                        if let heading = parsed.heading, let secContent = workingSections[parsed.slug] {
                            _ = try SectionOperations.extractHeadingSubtree(
                                from: secContent,
                                heading: heading,
                                sectionSlug: parsed.slug
                            )
                        }
                    }
                    let resolvedGuidance: String?
                    if let whenToUse {
                        let trimmed = whenToUse.trimmingCharacters(in: .whitespacesAndNewlines)
                        resolvedGuidance = trimmed.isEmpty ? nil : trimmed
                    } else {
                        resolvedGuidance = existing?.whenToUse
                    }
                    let nextRecipe = ContextPackRecipe(
                        budget: resolvedBudget,
                        include: resolvedInclude,
                        whenToUse: resolvedGuidance
                    )
                    workingConfig.contextPresets[presetName] = nextRecipe
                    configChanged = true

                    var previewLines: [DiffLine] = []
                    var lineID = 0
                    if let existing {
                        for l in formatPresetDiffSummary(name: presetName, recipe: existing) {
                            previewLines.append(DiffLine(id: lineID, kind: .removed, text: l))
                            lineID += 1
                        }
                    }
                    for l in formatPresetDiffSummary(name: presetName, recipe: nextRecipe) {
                        previewLines.append(DiffLine(id: lineID, kind: .added, text: l))
                        lineID += 1
                    }
                    opPreviews.append(OperationPreview(
                        id: index,
                        opName: op.opName,
                        summary: existing == nil ? "Create context preset \"\(presetName)\"" : "Update context preset \"\(presetName)\"",
                        addedTokens: 0,
                        removedTokens: 0,
                        diffLines: previewLines
                    ))
                }

            case .delete(let target, let baseVersion):
                switch target {
                case .section(let sectionSlug):
                    try BinderUtilities.validateIdentifier(sectionSlug, kind: "section")
                    guard let currentContent = workingSections[sectionSlug],
                          let currentVersion = sectionVersions[sectionSlug],
                          let def = workingConfig.sections.first(where: { $0.slug == sectionSlug }) else {
                        throw BinderError.sectionNotFound(project: request.project, section: sectionSlug)
                    }
                    guard let baseVersion, !baseVersion.isEmpty else {
                        throw BinderError.invalidOperation("delete for 'section:\(sectionSlug)' requires 'base_version' from read_section")
                    }
                    if currentVersion != baseVersion {
                        let conflict = StaleConflictInfo(
                            section: sectionSlug,
                            expectedBaseVersion: baseVersion,
                            currentBaseVersion: currentVersion,
                            currentContent: currentContent
                        )
                        let preview = ProposalPreview(
                            proposalID: request.id,
                            project: request.project,
                            operations: opPreviews,
                            totalAddedTokens: totalAdded,
                            totalRemovedTokens: totalRemoved,
                            isStale: true,
                            staleReason: "Section '\(sectionSlug)' changed since read (expected \(baseVersion), actual \(currentVersion))",
                            conflict: conflict,
                            secretFindings: secretFindings,
                            blockingDueItems: initialBlockingDueItems
                        )
                        return PlannedPlan(
                            preview: preview,
                            configChanged: false,
                            finalConfig: workingConfig,
                            sectionsToWrite: [:],
                            sectionsToDelete: [],
                            createdSections: [],
                            newInboxClips: [],
                            clipsToArchive: [:],
                            clipsToDelete: [:],
                            managedFilesToDelete: []
                        )
                    }
                    workingConfig.sections.removeAll { $0.slug == sectionSlug }
                    workingConfig.contextPack.include.removeAll { ContextPackInclude.parse($0).slug == sectionSlug }
                    for presetName in Array(workingConfig.contextPresets.keys) {
                        workingConfig.contextPresets[presetName]?.include.removeAll {
                            ContextPackInclude.parse($0).slug == sectionSlug
                        }
                    }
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
                    let entry: (clip: Clip, url: URL)
                    let inArchive: Bool
                    if let inboxEntry = inboxClips.removeValue(forKey: clipID) {
                        entry = inboxEntry
                        inArchive = false
                    } else if let archiveEntry = archiveClips.removeValue(forKey: clipID) {
                        entry = archiveEntry
                        inArchive = true
                    } else {
                        throw BinderError.clipNotFound(project: request.project, clipID: clipID)
                    }

                    clipsToArchive.removeValue(forKey: clipID)
                    clipsToDelete[clipID] = (entry.url, inArchive)
                    totalRemoved += entry.clip.tokens

                    var diffLines = entry.clip.body.components(separatedBy: "\n").enumerated().map {
                        DiffLine(id: $0.offset, kind: .removed, text: $0.element)
                    }
                    var summary = inArchive ? "Remove archived clip `\(clipID)`" : "Remove inbox clip `\(clipID)`"

                    if entry.clip.kind == .file {
                        if let managedURL = store.managedFileURL(project: request.project, fileRef: entry.clip.file),
                           FileManager.default.fileExists(atPath: managedURL.path) {
                            managedFilesToDelete.append(managedURL)
                            summary += " and Binder copy (original file untouched)"
                        }
                        for def in workingConfig.sections {
                            guard let current = workingSections[def.slug] else { continue }
                            let cleaned = SectionOperations.removeFileReference(
                                clipID: clipID,
                                fileRef: entry.clip.file,
                                from: current
                            )
                            if cleaned != current {
                                workingSections[def.slug] = cleaned
                                sectionVersions[def.slug] = BinderUtilities.versionHash(for: cleaned)
                                sectionsToWrite[def.slug] = cleaned
                                sectionsToDelete.remove(def.slug)
                                let (_, removed, secLines) = computeContextualDiff(before: current, after: cleaned)
                                totalRemoved += removed
                                let offset = diffLines.count
                                diffLines.append(contentsOf: secLines.enumerated().map {
                                    DiffLine(id: offset + $0.offset, kind: $0.element.kind, text: $0.element.text)
                                })
                            }
                        }
                    }

                    opPreviews.append(OperationPreview(
                        id: index,
                        opName: op.opName,
                        summary: summary,
                        addedTokens: 0,
                        removedTokens: entry.clip.tokens,
                        diffLines: diffLines
                    ))

                case .preset(let rawName):
                    let presetName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let removed = workingConfig.contextPresets.removeValue(forKey: presetName) else {
                        throw BinderError.invalidOperation("Context preset '\(presetName)' not found")
                    }
                    configChanged = true
                    let removedSummary = formatPresetDiffSummary(name: presetName, recipe: removed)
                    opPreviews.append(OperationPreview(
                        id: index,
                        opName: op.opName,
                        summary: "Delete context preset \"\(presetName)\"",
                        addedTokens: 0,
                        removedTokens: 0,
                        diffLines: removedSummary.enumerated().map { DiffLine(id: $0.offset, kind: .removed, text: $0.element) }
                    ))
                }
            }
        }

        let createdSections: [CreatedSectionInfo] = createdSectionSlugs.compactMap { slug in
            guard let def = workingConfig.sections.first(where: { $0.slug == slug }),
                  let version = sectionVersions[slug] else { return nil }
            return CreatedSectionInfo(slug: def.slug, title: def.title, baseVersion: version)
        }

        // Evaluate strict due-date section-write gate (`today >= due_date` for `due:` cues; `review:` never blocks).
        var blockingDueItems: [DueReminderItem] = []
        if hasGatedSectionWrite && !initialBlockingDueItems.isEmpty {
            let beforeBlocking = initialBlockingDueItems
            // Deleting an entire section that currently holds blocking `due:` items destroys the section rather than
            // clearing/checking-off/rescheduling the deadline, so it requires resolving the item first or `allow_overdue_write: true`.
            let deletedBlockingSection = sectionsToDelete.contains { deletedSlug in
                beforeBlocking.contains { $0.sectionSlug == deletedSlug }
            }

            if deletedBlockingSection {
                blockingDueItems = beforeBlocking
            } else {
                var finalSections: [String: SectionContent] = [:]
                for def in workingConfig.sections {
                    let content = workingSections[def.slug] ?? ""
                    finalSections[def.slug] = SectionContent(
                        slug: def.slug,
                        title: def.title,
                        style: def.effectiveStyle,
                        content: content,
                        estimatedTokens: store.estimator.estimate(content),
                        purpose: def.normalizedPurpose
                    )
                }
                let afterBlocking = ContextPackBuilder.scanDueReminders(
                    config: workingConfig,
                    sections: finalSections,
                    referenceDate: now,
                    lookaheadDays: 0,
                    timeZone: timeZone
                ).filter(\.isBlocking)

                if !afterBlocking.isEmpty {
                    let hasNonResolvingSectionOp = request.ops.contains { op in
                        switch op {
                        case .createSection, .fileClip, .delete:
                            return true
                        case .updateSection, .addClip, .archiveClips, .reorderSections, .setPreset:
                            return false
                        }
                    }
                    let updatedSectionSlugs = Set(request.ops.compactMap { op -> String? in
                        if case .updateSection(let slug, _, _, _, _, _, _, _) = op {
                            return slug
                        }
                        return nil
                    })
                    let beforeBySection = Dictionary(grouping: beforeBlocking, by: \.sectionSlug)
                    let afterBySection = Dictionary(grouping: afterBlocking, by: \.sectionSlug)

                    // Ensure non-mutated sections did not somehow gain blocking items.
                    let untouchedSectionsClean = afterBySection.keys.allSatisfy { slug in
                        updatedSectionSlugs.contains(slug) || (afterBySection[slug]?.count ?? 0) <= (beforeBySection[slug]?.count ?? 0)
                    }

                    let strictlyResolvesExistingBlockingOnly = !hasNonResolvingSectionOp
                        && !updatedSectionSlugs.isEmpty
                        && untouchedSectionsClean
                        && afterBlocking.count < beforeBlocking.count
                        && updatedSectionSlugs.allSatisfy { slug in
                            Self.sectionEditOnlyResolvesBlockingItems(
                                oldContent: initialSections[slug]?.content ?? "",
                                newContent: workingSections[slug] ?? "",
                                beforeItems: beforeBySection[slug] ?? [],
                                afterItems: afterBySection[slug] ?? []
                            )
                        }

                    if !strictlyResolvesExistingBlockingOnly {
                        // Return all currently active on-disk blocking items (`beforeBlocking`) so every `base_version`,
                        // `line_number`, and `line` matches the untouched on-disk files for 1-turn recovery.
                        blockingDueItems = beforeBlocking
                    }
                }
            }
        }

        let preview = ProposalPreview(
            proposalID: request.id,
            project: request.project,
            operations: opPreviews,
            totalAddedTokens: totalAdded,
            totalRemovedTokens: totalRemoved,
            secretFindings: secretFindings,
            blockingDueItems: blockingDueItems
        )
        return PlannedPlan(
            preview: preview,
            configChanged: configChanged,
            finalConfig: workingConfig,
            sectionsToWrite: sectionsToWrite,
            sectionsToDelete: sectionsToDelete,
            createdSections: createdSections,
            newInboxClips: newInboxClips,
            clipsToArchive: clipsToArchive,
            clipsToDelete: clipsToDelete,
            managedFilesToDelete: managedFilesToDelete
        )
    }

    /// Direct user action. Preserve the visible inbox order when appending to a section.
    package func organizeInbox(project: String, ids: [String], section: String?) throws {
        guard !ids.isEmpty, Set(ids).count == ids.count else {
            throw BinderError.invalidOperation("Select one or more distinct inbox clips.")
        }
        let operations: [ProposalOperation]
        let reason: String
        if let section {
            operations = ids.map { .fileClip(clipID: $0, section: section, position: "bottom") }
            reason = "File \(ids.count) clips into \(section)"
        } else {
            operations = [.archiveClips(clipIDs: ids)]
            reason = "Archive \(ids.count) clips in \(project)"
        }
        let result = apply(
            ProposalRequest(project: project, agent: "user", reason: reason, ops: operations),
            enforceDueGate: false
        )
        guard result.status == .applied else {
            throw BinderError.invalidOperation(result.error ?? result.note ?? "Could not organize inbox.")
        }
    }

    public func preview(
        _ request: ProposalRequest,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> ProposalPreview {
        try simulate(request, now: now, timeZone: timeZone).preview
    }

    /// Truly atomic all-or-nothing application: validates the full op sequence in-memory first,
    /// snapshots touched files for rollback on I/O error, writes changes, commits explicitly touched paths
    /// as one git commit, and updates the FTS5 search index.
    public func apply(
        _ request: ProposalRequest,
        overrideOps: [ProposalOperation]? = nil,
        reviewerNote: String? = nil,
        now: Date = Date(),
        timeZone: TimeZone = .current,
        enforceDueGate: Bool = true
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
            plan = try simulate(effectiveRequest, now: now, timeZone: timeZone)
        } catch let err as BinderError {
            if case .staleVersion = err {
                return ProposalResult(id: request.id, status: .stale, decidedAt: now, error: err.localizedDescription)
            }
            return ProposalResult(id: request.id, status: .failed, decidedAt: now, error: err.localizedDescription)
        } catch {
            return ProposalResult(id: request.id, status: .failed, decidedAt: now, error: error.localizedDescription)
        }

        if plan.preview.isStale {
            return ProposalResult(
                id: request.id,
                status: .stale,
                decidedAt: now,
                error: plan.preview.staleReason,
                conflict: plan.preview.conflict
            )
        }

        if enforceDueGate && !plan.preview.blockingDueItems.isEmpty && !effectiveRequest.allowOverdueWrite {
            let blocking = plan.preview.blockingDueItems
            let versions = Dictionary(
                blocking.map { ($0.sectionSlug, $0.baseVersion) },
                uniquingKeysWith: { first, _ in first }
            )
            return ProposalResult(
                id: request.id,
                status: .dueItemsBlocking,
                decidedAt: now,
                error: "Project '\(effectiveRequest.project)' has \(blocking.count) due/overdue deadline(s) blocking unrelated section writes. Resolve (check off [x], strike ~~…~~, remove, or reschedule) the due item(s) first, or ask the user before setting allow_overdue_write: true.",
                sectionVersions: versions,
                blockingDueItems: blocking
            )
        }

        // Snapshot existing files we are about to overwrite or delete so any unexpected I/O failure rolls back cleanly.
        let slug = effectiveRequest.project
        let fm = FileManager.default
        var backups: [URL: Data?] = [:] // nil means file did not exist prior to apply

        func snapshot(_ url: URL) throws {
            guard backups[url] == nil else { return }
            let original = fm.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            backups.updateValue(original, forKey: url)
        }

        var touchedPaths: [String] = []
        do {
            if plan.configChanged {
                let cfgURL = store.projectConfigURL(for: slug)
                try snapshot(cfgURL)
                let yaml = try plan.finalConfig.encodeToYAML()
                try BinderUtilities.writeAtomically(Data(yaml.utf8), to: cfgURL)
                touchedPaths.append("\(slug)/project.yaml")
            }

            for (secSlug, content) in plan.sectionsToWrite {
                let secURL = store.sectionFileURL(project: slug, section: secSlug)
                try snapshot(secURL)
                try BinderUtilities.writeAtomically(Data(content.utf8), to: secURL)
                touchedPaths.append("\(slug)/sections/\(secSlug).md")
            }

            for secSlug in plan.sectionsToDelete {
                let secURL = store.sectionFileURL(project: slug, section: secSlug)
                try snapshot(secURL)
                if fm.fileExists(atPath: secURL.path) {
                    try fm.removeItem(at: secURL)
                }
                touchedPaths.append("\(slug)/sections/\(secSlug).md")
            }

            for clip in plan.newInboxClips {
                let dest = store.inboxURL(for: slug).appendingPathComponent(clip.filename)
                try snapshot(dest)
                let serialized = try clip.serialize()
                try BinderUtilities.writeAtomically(Data(serialized.utf8), to: dest)
                touchedPaths.append("\(slug)/inbox/\(clip.filename)")
            }

            try fm.createDirectory(at: store.archiveURL(for: slug), withIntermediateDirectories: true)
            for (_, srcURL) in plan.clipsToArchive {
                let destURL = store.archiveURL(for: slug).appendingPathComponent(srcURL.lastPathComponent)
                try snapshot(srcURL)
                try snapshot(destURL)
                try fm.moveItem(at: srcURL, to: destURL)
                touchedPaths.append("\(slug)/inbox/\(srcURL.lastPathComponent)")
                touchedPaths.append("\(slug)/archive/\(srcURL.lastPathComponent)")
            }

            for (_, info) in plan.clipsToDelete {
                try snapshot(info.url)
                if fm.fileExists(atPath: info.url.path) {
                    try fm.removeItem(at: info.url)
                }
                let folder = info.inArchive ? "archive" : "inbox"
                touchedPaths.append("\(slug)/\(folder)/\(info.url.lastPathComponent)")
            }

            for managedURL in plan.managedFilesToDelete {
                try snapshot(managedURL)
                if fm.fileExists(atPath: managedURL.path) {
                    try fm.removeItem(at: managedURL)
                }
                touchedPaths.append("\(slug)/files/\(managedURL.lastPathComponent)")
            }

            let commitHash = try git.commit(
                paths: touchedPaths,
                actor: effectiveRequest.agent,
                reason: effectiveRequest.reason
            )

            // Keep FTS5 search index fresh.
            try? SQLiteSearchIndex(dbURL: store.indexSQLiteURL).rebuild(from: store)

            let updatedSectionVersions = Dictionary(
                uniqueKeysWithValues: plan.sectionsToWrite.map { ($0.key, BinderUtilities.versionHash(for: $0.value)) }
            )

            return ProposalResult(
                id: request.id,
                status: .applied,
                note: reviewerNote,
                commitHash: commitHash,
                decidedAt: now,
                createdClips: plan.newInboxClips.isEmpty ? nil : plan.newInboxClips.map(\.id),
                createdSections: plan.createdSections.isEmpty ? nil : plan.createdSections,
                sectionVersions: updatedSectionVersions.isEmpty ? nil : updatedSectionVersions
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

    private func formatPresetDiffSummary(name: String, recipe: ContextPackRecipe) -> [String] {
        var lines = [
            "preset: \(name)",
            "  budget: \(recipe.budget)",
            "  include: [\(recipe.include.joined(separator: ", "))]"
        ]
        if let hint = recipe.whenToUse, !hint.isEmpty {
            lines.append("  when_to_use: \(hint)")
        }
        return lines
    }

    /// Verifies that when a project still has unresolved blocking deadlines after simulation (`!afterBlocking.isEmpty`),
    /// a section mutation in `slug` strictly resolved one or more of `beforeItems` in-place (leaving all other non-empty
    /// lines in `oldContent` intact and inserting no extra unrelated lines).
    private static func sectionEditOnlyResolvesBlockingItems(
        oldContent: String,
        newContent: String,
        beforeItems: [DueReminderItem],
        afterItems: [DueReminderItem]
    ) -> Bool {
        guard !beforeItems.isEmpty, afterItems.count < beforeItems.count else {
            return false
        }

        // Match each remaining `afterItem` to a distinct `beforeItem` (multiplicity-aware) so we identify
        // which `beforeItems` remain unresolved (fixed anchors) vs which were resolved (mutable slots).
        var unmatchedBeforeIndices = Set(beforeItems.indices)
        for afterItem in afterItems {
            if let exactIdx = unmatchedBeforeIndices.first(where: {
                beforeItems[$0].dueDate == afterItem.dueDate
                    && beforeItems[$0].summary == afterItem.summary
                    && beforeItems[$0].line == afterItem.line
            }) {
                unmatchedBeforeIndices.remove(exactIdx)
            } else if let summaryIdx = unmatchedBeforeIndices.first(where: {
                beforeItems[$0].dueDate == afterItem.dueDate
                    && beforeItems[$0].summary == afterItem.summary
            }) {
                unmatchedBeforeIndices.remove(summaryIdx)
            } else {
                return false
            }
        }
        guard !unmatchedBeforeIndices.isEmpty else { return false }

        let oldLines = oldContent.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let newLines = newContent.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")

        var resolvedOldLineIndices = Set<Int>()
        for bIdx in unmatchedBeforeIndices {
            let item = beforeItems[bIdx]
            let start = max(0, item.lineNumber - 1)
            let span = max(1, item.line.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").count)
            let end = min(oldLines.count, start + span)
            if start < end {
                for idx in start..<end {
                    resolvedOldLineIndices.insert(idx)
                }
            }
        }

        var fixedAnchors: [String] = []
        var gapBudgets: [Int] = [0]
        for (idx, line) in oldLines.enumerated() {
            if resolvedOldLineIndices.contains(idx) {
                gapBudgets[gapBudgets.count - 1] += 1
            } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                fixedAnchors.append(line)
                gapBudgets.append(0)
            }
        }

        let newNonEmpty = newLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        var reachable = Set(0 ... min(newNonEmpty.count, gapBudgets[0]))
        for g in 0 ..< fixedAnchors.count {
            let anchor = fixedAnchors[g]
            let nextBudget = gapBudgets[g + 1]
            var nextReachable = Set<Int>()
            for pos in reachable where pos < newNonEmpty.count && newNonEmpty[pos] == anchor {
                let afterAnchor = pos + 1
                let upper = min(newNonEmpty.count, afterAnchor + nextBudget)
                for k in afterAnchor ... upper {
                    nextReachable.insert(k)
                }
            }
            if nextReachable.isEmpty {
                return false
            }
            reachable = nextReachable
        }
        return reachable.contains(newNonEmpty.count)
    }
}
