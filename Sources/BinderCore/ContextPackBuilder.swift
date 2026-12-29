import Foundation

public enum ContextPackSectionStatus: String, Codable, Sendable, Equatable {
    case included
    case cut
    case skipped
}

public enum ContextPackSkipReason: String, Codable, Sendable, Equatable {
    case notInRecipe = "not_in_recipe"
    case overBudget = "over_budget"

    public var displayLabel: String {
        switch self {
        case .notInRecipe: return "not in recipe"
        case .overBudget: return "over budget"
        }
    }
}

public struct DueReminderItem: Codable, Sendable, Equatable {
    public var sectionSlug: String
    public var dueDate: String
    public var isOverdue: Bool
    public var isDueToday: Bool
    public var summary: String

    public init(
        sectionSlug: String,
        dueDate: String,
        isOverdue: Bool,
        isDueToday: Bool,
        summary: String
    ) {
        self.sectionSlug = sectionSlug
        self.dueDate = dueDate
        self.isOverdue = isOverdue
        self.isDueToday = isDueToday
        self.summary = summary
    }
}

public struct ContextPackManifestEntry: Codable, Sendable, Equatable {
    public var slug: String
    public var title: String
    public var purpose: String?
    public var baseVersion: String?
    public var totalTokens: Int
    public var includedTokens: Int
    public var status: ContextPackSectionStatus
    public var skipReason: ContextPackSkipReason?
    public var note: String?

    public init(
        slug: String,
        title: String,
        totalTokens: Int,
        includedTokens: Int,
        status: ContextPackSectionStatus,
        note: String? = nil,
        baseVersion: String? = nil,
        purpose: String? = nil,
        skipReason: ContextPackSkipReason? = nil
    ) {
        self.slug = slug
        self.title = title
        self.purpose = purpose
        self.baseVersion = baseVersion
        self.totalTokens = totalTokens
        self.includedTokens = includedTokens
        self.status = status
        self.skipReason = skipReason
        self.note = note
    }
}

public struct ContextPack: Sendable, Equatable {
    public var projectSlug: String
    public var projectName: String
    public var budgetTokens: Int
    public var usedTokens: Int
    public var markdown: String
    public var manifest: [ContextPackManifestEntry]
    public var dueItems: [DueReminderItem]

    public init(
        projectSlug: String,
        projectName: String,
        budgetTokens: Int,
        usedTokens: Int,
        markdown: String,
        manifest: [ContextPackManifestEntry],
        dueItems: [DueReminderItem] = []
    ) {
        self.projectSlug = projectSlug
        self.projectName = projectName
        self.budgetTokens = budgetTokens
        self.usedTokens = usedTokens
        self.markdown = markdown
        self.manifest = manifest
        self.dueItems = dueItems
    }
}

public struct ContextPackBuilder: Sendable {
    public static let defaultDueLookaheadDays: Int = 2

    public var estimator: TokenEstimator

    public init(estimator: TokenEstimator = TokenEstimator()) {
        self.estimator = estimator
    }

    /// Assembles a token-budgeted context pack from a project's sections in recipe order.
    public func build(
        projectSlug: String,
        config: ProjectConfig,
        sections: [String: SectionContent],
        budgetOverride: Int? = nil,
        includeOverride: [String]? = nil,
        includeAll: Bool = false,
        dueLookaheadDays: Int = ContextPackBuilder.defaultDueLookaheadDays,
        timeZone: TimeZone = .current,
        builtAt: Date = Date()
    ) -> ContextPack {
        let budget = max(0, budgetOverride ?? config.contextPack.budget)
        let rawIncludeList = includeAll ? ["*"] : (includeOverride ?? config.contextPack.include)
        let includeSpecs = Self.expandIncludeSpecs(rawIncludeList.map(ContextPackInclude.parse), sections: config.sections)
        let defsBySlug = Dictionary(uniqueKeysWithValues: config.sections.map { ($0.slug, $0) })

        let dueItems = Self.scanDueReminders(
            config: config,
            sections: sections,
            referenceDate: builtAt,
            lookaheadDays: dueLookaheadDays,
            timeZone: timeZone
        )

        var header = "# \(config.name)\n"
        if !config.description.isEmpty {
            header += "\(config.description)\n"
        }
        header += "_Context pack built \(BinderUtilities.formatISO8601(builtAt)) · Budget: ~\(budget) tokens_\n"

        let summary = "### Context Pack Manifest\nDetails omitted to fit budget.\n"
        let minimum = estimator.estimate("\n" + summary)
        if estimator.estimate(header) + minimum > budget {
            header = "# Context pack\n"
        }
        // Limit manifest space so large projects still get useful section content.
        let compactRows = config.sections.map { "- \($0.slug): included\n" }.joined()
        let reserve = max(minimum, min(budget / 4, estimator.estimate("\n### Context Pack Manifest\n" + compactRows)))

        if !dueItems.isEmpty {
            let banner = Self.formatDueBanner(dueItems)
            let candidateHeader = header + "\n" + banner
            if estimator.estimate(candidateHeader) + reserve <= budget {
                header = candidateHeader
            }
        }

        var remaining = max(0, budget - estimator.estimate(header) - reserve)

        var bodyBlocks: [String] = [header]
        var manifest: [ContextPackManifestEntry] = []
        var manifestIndexBySlug: [String: Int] = [:]
        var budgetExhausted = false
        var includedSlugs = Set<String>()

        for spec in includeSpecs {
            guard let section = sections[spec.slug] else { continue }
            let purpose = defsBySlug[section.slug]?.normalizedPurpose ?? section.purpose
            includedSlugs.insert(spec.slug)

            let fullBody = normalizeSectionBody(from: section.content, title: section.title, slug: section.slug)
            let fullSectionBlock = formatSectionBlock(
                title: section.title,
                slug: section.slug,
                baseVersion: section.baseVersion,
                headingLabel: nil,
                body: fullBody
            )
            let totalSectionTokens = estimator.estimate("\n" + fullSectionBlock)

            func recordManifest(
                includedTokens: Int,
                status: ContextPackSectionStatus,
                skipReason: ContextPackSkipReason?,
                note: String?,
                sectionTotalTokens: Int = totalSectionTokens
            ) {
                if let existingIdx = manifestIndexBySlug[section.slug] {
                    // Coalesce multiple `section#Heading` slices for the same section into one manifest entry.
                    manifest[existingIdx].includedTokens += includedTokens
                    manifest[existingIdx].totalTokens = max(
                        manifest[existingIdx].totalTokens,
                        sectionTotalTokens,
                        manifest[existingIdx].includedTokens
                    )
                    if status == .included && manifest[existingIdx].status == .skipped {
                        manifest[existingIdx].status = .cut
                        manifest[existingIdx].skipReason = nil
                    } else if status == .cut {
                        manifest[existingIdx].status = .cut
                        manifest[existingIdx].skipReason = nil
                    }
                    if let note {
                        if let prev = manifest[existingIdx].note {
                            manifest[existingIdx].note = "\(prev); \(note)"
                        } else {
                            manifest[existingIdx].note = note
                        }
                    }
                } else {
                    manifestIndexBySlug[section.slug] = manifest.count
                    manifest.append(ContextPackManifestEntry(
                        slug: section.slug,
                        title: section.title,
                        totalTokens: max(sectionTotalTokens, includedTokens),
                        includedTokens: includedTokens,
                        status: status,
                        note: note,
                        baseVersion: section.baseVersion,
                        purpose: purpose,
                        skipReason: skipReason
                    ))
                }
            }

            let preparedContent: String
            var sliceNote: String?
            var headingLabel: String?

            if let headingQuery = spec.heading {
                if let extracted = try? SectionOperations.extractHeadingSubtree(
                    from: section.content,
                    heading: headingQuery,
                    sectionSlug: section.slug
                ) {
                    preparedContent = extracted.content
                    headingLabel = extracted.heading.title
                    sliceNote = "heading: \(extracted.heading.rawLine)"
                } else {
                    recordManifest(
                        includedTokens: 0,
                        status: .skipped,
                        skipReason: nil,
                        note: "heading '\(headingQuery)' not found"
                    )
                    continue
                }
            } else if section.style == .log {
                let (_, entries) = SectionOperations.parseLogEntries(from: section.content)
                preparedContent = SectionOperations.newestLogMarkdown(from: section.content, limit: spec.lastCount)
                if let limit = spec.lastCount, entries.count > limit {
                    sliceNote = "last \(limit) of \(entries.count) entries"
                }
            } else {
                preparedContent = section.content
            }

            let preparedBody: String
            if headingLabel != nil {
                // Keep the matched sub-section heading line intact (demoting any embedded H1s if present).
                preparedBody = demoteEmbeddedH1s(in: preparedContent.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                preparedBody = normalizeSectionBody(from: preparedContent, title: section.title, slug: section.slug)
            }

            let sectionHeader = formatSectionHeader(
                title: section.title,
                slug: section.slug,
                baseVersion: section.baseVersion,
                headingLabel: headingLabel
            ) + "\n\n"
            let preparedBlock = formatSectionBlock(
                title: section.title,
                slug: section.slug,
                baseVersion: section.baseVersion,
                headingLabel: headingLabel,
                body: preparedBody
            )
            let preparedTokens = estimator.estimate("\n" + preparedBlock)
            let manifestTotalTokens = max(totalSectionTokens, preparedTokens)

            if budgetExhausted || remaining <= 0 {
                recordManifest(includedTokens: 0, status: .skipped, skipReason: .overBudget, note: sliceNote, sectionTotalTokens: manifestTotalTokens)
                continue
            }

            if preparedTokens <= remaining {
                bodyBlocks.append(preparedBlock)
                remaining -= preparedTokens
                recordManifest(includedTokens: preparedTokens, status: .included, skipReason: nil, note: sliceNote, sectionTotalTokens: manifestTotalTokens)
            } else {
                // Cut at a paragraph (or line) boundary for the first section that exceeds remaining budget.
                let truncated = truncateAtParagraphBoundary(
                    header: sectionHeader,
                    content: preparedBody,
                    maxTokens: remaining - 1
                )
                // If no paragraph or line fits, later short sections can still be useful.
                if let truncated {
                    budgetExhausted = true
                    let used = estimator.estimate(truncated)
                    bodyBlocks.append(truncated)
                    remaining = max(0, remaining - used)
                    recordManifest(includedTokens: used, status: .cut, skipReason: nil, note: sliceNote, sectionTotalTokens: manifestTotalTokens)
                } else {
                    recordManifest(includedTokens: 0, status: .skipped, skipReason: .overBudget, note: sliceNote, sectionTotalTokens: manifestTotalTokens)
                }
            }
        }

        // Also list any project sections not in the recipe as skipped (not in recipe) so the agent knows they exist.
        for def in config.sections where !includedSlugs.contains(def.slug) {
            let totalTokens: Int
            let baseVersion: String?
            if let section = sections[def.slug] {
                let fullBody = normalizeSectionBody(from: section.content, title: section.title, slug: section.slug)
                let block = formatSectionBlock(
                    title: section.title,
                    slug: section.slug,
                    baseVersion: section.baseVersion,
                    headingLabel: nil,
                    body: fullBody
                )
                totalTokens = estimator.estimate("\n" + block)
                baseVersion = section.baseVersion
            } else {
                totalTokens = 0
                baseVersion = nil
            }
            manifest.append(ContextPackManifestEntry(
                slug: def.slug,
                title: def.title,
                totalTokens: totalTokens,
                includedTokens: 0,
                status: .skipped,
                note: nil,
                baseVersion: baseVersion,
                purpose: def.normalizedPurpose,
                skipReason: .notInRecipe
            ))
        }

        var manifestBlock = "---\n### Context Pack Manifest\n"
        for entry in manifest {
            let titleLabel = entry.purpose.map { "\(entry.title) — \($0)" } ?? entry.title
            let versionLabel = entry.baseVersion.map { ", base_version: `\($0)`" } ?? ""
            let noteSuffix = entry.note.map { " — \($0)" } ?? ""
            switch entry.status {
            case .included, .cut:
                manifestBlock += "- `\(entry.slug)` (\(titleLabel)): \(entry.status.rawValue) (~\(entry.includedTokens)/\(entry.totalTokens) tokens\(versionLabel)\(noteSuffix))\n"
            case .skipped:
                let reasonPrefix = entry.skipReason.map { "\($0.displayLabel); " } ?? ""
                manifestBlock += "- `\(entry.slug)` (\(titleLabel)): skipped (\(reasonPrefix)~\(entry.includedTokens)/\(entry.totalTokens) tokens\(versionLabel)\(noteSuffix))\n"
            }
        }
        let body = bodyBlocks.joined(separator: "\n")
        var fullMarkdown = body + "\n" + manifestBlock
        if estimator.estimate(fullMarkdown) > budget {
            let compact = manifest.map { entry -> String in
                if entry.status == .skipped, let reason = entry.skipReason {
                    return "- \(entry.slug): skipped (\(reason.displayLabel))\n"
                }
                return "- \(entry.slug): \(entry.status.rawValue)\n"
            }.joined()
            fullMarkdown = body + "\n### Context Pack Manifest\n" + compact
        }
        if estimator.estimate(fullMarkdown) > budget {
            fullMarkdown = body + "\n" + summary
        }
        if estimator.estimate(fullMarkdown) > budget {
            // Even a minimal header and summary cannot fit. All entries are skipped.
            fullMarkdown = String("Budget too small for context pack.".prefix(budget))
        }
        return ContextPack(
            projectSlug: projectSlug,
            projectName: config.name,
            budgetTokens: budget,
            usedTokens: estimator.estimate(fullMarkdown),
            markdown: fullMarkdown,
            manifest: manifest,
            dueItems: dueItems
        )
    }

    /// Expands `"*"` wildcards into all unmentioned project sections in configured order and deduplicates repeated entries.
    public static func expandIncludeSpecs(_ specs: [ContextPackInclude], sections: [SectionDefinition]) -> [ContextPackInclude] {
        let explicitSlugs = Set(specs.filter { !$0.isWildcard }.map(\.slug))
        var expanded: [ContextPackInclude] = []
        var emittedWildcard = false
        var seenWholeSlugs = Set<String>()
        var seenExactSpecs = Set<String>()

        for spec in specs {
            if spec.isWildcard {
                guard !emittedWildcard else { continue }
                emittedWildcard = true
                for def in sections where !explicitSlugs.contains(def.slug) && seenWholeSlugs.insert(def.slug).inserted {
                    seenExactSpecs.insert(def.slug)
                    expanded.append(ContextPackInclude(slug: def.slug))
                }
            } else if let heading = spec.heading {
                guard !seenWholeSlugs.contains(spec.slug) else { continue }
                let key = "\(spec.slug)#\(heading.lowercased())"
                if seenExactSpecs.insert(key).inserted {
                    expanded.append(spec)
                }
            } else {
                if seenWholeSlugs.insert(spec.slug).inserted {
                    seenExactSpecs.insert(spec.slug)
                    expanded.append(spec)
                }
            }
        }
        return expanded
    }

    // MARK: - Due / Review Cue Scanning

    /// Scans project sections for `<!-- due: YYYY-MM-DD -->`, `<!-- review: YYYY-MM-DD -->`,
    /// `[due: YYYY-MM-DD]`, `(due: YYYY-MM-DD)`, `[review: YYYY-MM-DD]`, or `(review: YYYY-MM-DD)` cues
    /// outside fenced code blocks and inline backtick code spans.
    public static func scanDueReminders(
        config: ProjectConfig,
        sections: [String: SectionContent],
        referenceDate: Date = Date(),
        lookaheadDays: Int = ContextPackBuilder.defaultDueLookaheadDays,
        timeZone: TimeZone = .current
    ) -> [DueReminderItem] {
        guard lookaheadDays >= 0 else { return [] }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false

        let todayStr = formatter.string(from: referenceDate)
        guard let todayStart = formatter.date(from: todayStr),
              let cutoffDate = calendar.date(byAdding: .day, value: lookaheadDays, to: todayStart) else {
            return []
        }
        let cutoffStr = formatter.string(from: cutoffDate)

        let patterns = [
            #"<!--\s*(?:due|review)\s*:?\s*(\d{4}-\d{2}-\d{2})\s*-->"#,
            #"[\[\(]\s*(?:due|review)\s*:?\s*(\d{4}-\d{2}-\d{2})\s*[\]\)]"#
        ]
        let regexes = patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

        var collected: [(order: Int, item: DueReminderItem)] = []
        var nextOrder = 0

        for def in config.sections {
            guard let section = sections[def.slug] else { continue }
            let lines = section.content.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            var fenceTracker = MarkdownFenceTracker()

            for (lineIdx, rawLine) in lines.enumerated() {
                if fenceTracker.processLine(rawLine) { continue }
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                if isCompletedOrStruckLine(trimmed, cueRegexes: regexes) { continue }

                // Blank out inline `...` code spans and `~~...~~` struck spans so docs/resolved tags never trigger live reminders.
                let scannable = blankOutStrikethroughSpans(in: blankOutInlineCodeSpans(in: rawLine))
                let nsScan = scannable as NSString
                let fullRange = NSRange(location: 0, length: nsScan.length)

                var validDates: [String] = []
                for rx in regexes {
                    for m in rx.matches(in: scannable, options: [], range: fullRange) where m.numberOfRanges > 1 {
                        let dateCandidate = nsScan.substring(with: m.range(at: 1))
                        if formatter.date(from: dateCandidate) != nil {
                            validDates.append(dateCandidate)
                        }
                    }
                }

                guard let dueDate = validDates.min(), dueDate <= cutoffStr else { continue }

                var summary = cleanDueLineSummary(rawLine, regexes: regexes)
                if summary.isEmpty {
                    // Fall back to adjacent non-empty, uncompleted prose/heading line if the comment stood on its own line.
                    if lineIdx + 1 < lines.count {
                        let nextTrimmed = lines[lineIdx + 1].trimmingCharacters(in: .whitespaces)
                        if isCompletedOrStruckLine(nextTrimmed, cueRegexes: regexes) {
                            continue
                        }
                        summary = cleanDueLineSummary(lines[lineIdx + 1], regexes: regexes)
                    }
                    if summary.isEmpty, lineIdx > 0 {
                        let prevTrimmed = lines[lineIdx - 1].trimmingCharacters(in: .whitespaces)
                        if !isCompletedOrStruckLine(prevTrimmed, cueRegexes: regexes) {
                            summary = cleanDueLineSummary(lines[lineIdx - 1], regexes: regexes)
                        }
                    }
                    if summary.isEmpty {
                        summary = def.title
                    }
                }
                if summary.count > 140 {
                    summary = String(summary.prefix(139)).trimmingCharacters(in: .whitespaces) + "…"
                }

                let item = DueReminderItem(
                    sectionSlug: def.slug,
                    dueDate: dueDate,
                    isOverdue: dueDate < todayStr,
                    isDueToday: dueDate == todayStr,
                    summary: summary
                )
                collected.append((nextOrder, item))
                nextOrder += 1
            }
        }

        return collected
            .sorted { lhs, rhs in
                if lhs.item.dueDate != rhs.item.dueDate {
                    return lhs.item.dueDate < rhs.item.dueDate
                }
                return lhs.order < rhs.order
            }
            .map(\.item)
    }

    private static func formatDueBanner(_ items: [DueReminderItem]) -> String {
        var out = "> **Due / Review Items (\(items.count)):**\n"
        for item in items {
            let statusLabel: String
            if item.isOverdue {
                statusLabel = "overdue \(item.dueDate)"
            } else if item.isDueToday {
                statusLabel = "due today \(item.dueDate)"
            } else {
                statusLabel = "due \(item.dueDate)"
            }
            out += "> - `\(item.sectionSlug)` (\(statusLabel)): \(item.summary)\n"
        }
        return out
    }

    private static func stripLeadingListAndQuotePrefixes(_ input: String) -> String {
        var body = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            for prefix in ["> ", "- ", "* ", "+ "] where body.hasPrefix(prefix) {
                body = String(body.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                changed = true
            }
            // Strip numbered list marker like `1. ` or `1) `
            if let sepIdx = body.firstIndex(where: { $0 == "." || $0 == ")" }), sepIdx > body.startIndex {
                let digits = body[..<sepIdx]
                let rest = body[body.index(after: sepIdx)...]
                if digits.allSatisfy({ $0.isASCII && $0.isNumber }) && rest.hasPrefix(" ") {
                    body = rest.trimmingCharacters(in: .whitespaces)
                    changed = true
                }
            }
        }
        return body
    }

    private static func isCompletedOrStruckLine(_ trimmed: String, cueRegexes: [NSRegularExpression]) -> Bool {
        let body = stripLeadingListAndQuotePrefixes(trimmed)
        if body.lowercased().hasPrefix("[x]") {
            return true
        }
        if body.hasPrefix("~~") && body.hasSuffix("~~") && body.count > 4 {
            return true
        }
        // Also recognize lines whose prose is struck out before a trailing `<!-- due: ... -->` comment or tag.
        var withoutCues = body
        for rx in cueRegexes {
            let range = NSRange(location: 0, length: (withoutCues as NSString).length)
            withoutCues = rx.stringByReplacingMatches(in: withoutCues, options: [], range: range, withTemplate: "")
        }
        let cleanWithoutCues = stripLeadingListAndQuotePrefixes(withoutCues)
        if cleanWithoutCues.hasPrefix("~~") && cleanWithoutCues.hasSuffix("~~") && cleanWithoutCues.count > 4 {
            return true
        }
        return false
    }

    private static func blankOutStrikethroughSpans(in line: String) -> String {
        var chars = Array(line)
        var i = 0
        while i + 1 < chars.count {
            if chars[i] == "~" && chars[i + 1] == "~" {
                var j = i + 2
                var closeIdx: Int?
                while j + 1 < chars.count {
                    if chars[j] == "~" && chars[j + 1] == "~" {
                        closeIdx = j
                        break
                    }
                    j += 1
                }
                if let closeIdx {
                    for k in i..<(closeIdx + 2) {
                        chars[k] = " "
                    }
                    i = closeIdx + 2
                    continue
                }
            }
            i += 1
        }
        return String(chars)
    }

    private static func blankOutInlineCodeSpans(in line: String) -> String {
        var chars = Array(line)
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                var tickLen = 1
                while i + tickLen < chars.count && chars[i + tickLen] == "`" {
                    tickLen += 1
                }
                // Find matching closing run of `tickLen` backticks
                var j = i + tickLen
                var closeStart: Int?
                while j <= chars.count - tickLen {
                    if chars[j..<(j + tickLen)].allSatisfy({ $0 == "`" }) {
                        let afterClose = j + tickLen
                        if afterClose == chars.count || chars[afterClose] != "`" {
                            closeStart = j
                            break
                        }
                    }
                    j += 1
                }
                if let closeStart {
                    for k in i..<(closeStart + tickLen) {
                        chars[k] = " "
                    }
                    i = closeStart + tickLen
                    continue
                } else {
                    i += tickLen
                    continue
                }
            }
            i += 1
        }
        return String(chars)
    }

    private static func cleanDueLineSummary(_ line: String, regexes: [NSRegularExpression]) -> String {
        var text = line
        for rx in regexes {
            let range = NSRange(location: 0, length: (text as NSString).length)
            text = rx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }
        var trimmed = stripLeadingListAndQuotePrefixes(text)
        let prefixes = ["[ ] ", "### ", "## ", "# "]
        var stripped = true
        while stripped {
            stripped = false
            for p in prefixes where trimmed.hasPrefix(p) {
                trimmed = String(trimmed.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
                stripped = true
            }
        }
        // Collapse trailing empty colon/dash punctuation if a bullet header ended right before the tag
        while trimmed.hasSuffix("—") || trimmed.hasSuffix("–") {
            trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    // MARK: - Heading Normalization & Truncation

    private func normalizeSectionBody(from content: String, title: String, slug: String) -> String {
        let trimmed = content.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var lines = trimmed.components(separatedBy: "\n")
        if let first = lines.first, first.hasPrefix("# ") {
            let heading = String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if Self.headingMatchesSectionIdentity(heading, title: title, slug: slug) {
                lines.removeFirst()
            } else {
                lines[0] = "### " + heading
            }
        }
        let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return demoteEmbeddedH1s(in: body)
    }

    private static func headingMatchesSectionIdentity(_ heading: String, title: String, slug: String) -> Bool {
        func key(_ s: String) -> String {
            s.lowercased()
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        let hKey = key(heading)
        guard !hKey.isEmpty else { return false }
        return hKey == key(title) || hKey == key(slug)
    }

    /// Demotes any remaining top-level `# Heading` lines (outside fenced code blocks) to `### Heading`
    /// so no H1 appears nested beneath a `## <Title> (\`<slug>\`)` section wrapper.
    private func demoteEmbeddedH1s(in text: String) -> String {
        guard !text.isEmpty else { return "" }
        var lines = text.components(separatedBy: "\n")
        var fenceTracker = MarkdownFenceTracker()
        for idx in lines.indices {
            if fenceTracker.processLine(lines[idx]) { continue }
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") {
                let rest = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    lines[idx] = "### " + rest
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private func formatSectionHeader(title: String, slug: String, baseVersion: String, headingLabel: String?) -> String {
        let titlePart = headingLabel.map { "\(title) — \($0)" } ?? title
        if baseVersion.isEmpty {
            return "## \(titlePart) (`\(slug)`)"
        }
        return "## \(titlePart) (`\(slug)` · v: `\(baseVersion)`)"
    }

    private func formatSectionBlock(
        title: String,
        slug: String,
        baseVersion: String,
        headingLabel: String?,
        body: String
    ) -> String {
        let header = formatSectionHeader(title: title, slug: slug, baseVersion: baseVersion, headingLabel: headingLabel)
        if body.isEmpty {
            return header + "\n"
        }
        return header + "\n\n" + body + "\n"
    }

    private func truncateAtParagraphBoundary(header: String, content: String, maxTokens: Int) -> String? {
        let footer = "\n\n_[Section cut to fit context pack budget — call `read_section` for full content]_\n"
        let overhead = estimator.estimate(header + footer)
        guard maxTokens > overhead + 10 else { return nil }

        let paragraphs = content
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var kept: [String] = []
        var used = overhead
        for para in paragraphs {
            let paraTokens = estimator.estimate(para + "\n\n")
            if used + paraTokens <= maxTokens {
                kept.append(para)
                used += paraTokens
            } else {
                // Fall back to whole lines inside a large unbroken block (e.g., dense bullet lists).
                let lines = para.components(separatedBy: "\n")
                if lines.count > 1 {
                    var keptLines: [String] = []
                    for line in lines {
                        let lineTokens = estimator.estimate(line + "\n")
                        if used + lineTokens <= maxTokens {
                            keptLines.append(line)
                            used += lineTokens
                        } else {
                            break
                        }
                    }
                    if !keptLines.isEmpty {
                        kept.append(keptLines.joined(separator: "\n"))
                    }
                }
                break
            }
        }

        guard !kept.isEmpty else { return nil }
        return header + kept.joined(separator: "\n\n") + footer
    }
}
