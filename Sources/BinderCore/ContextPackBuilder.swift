import Foundation

public enum ContextPackSectionStatus: String, Codable, Sendable, Equatable {
    case included
    case cut
    case skipped
}

public struct ContextPackManifestEntry: Codable, Sendable, Equatable {
    public var slug: String
    public var title: String
    public var totalTokens: Int
    public var includedTokens: Int
    public var status: ContextPackSectionStatus
    public var note: String?

    public init(
        slug: String,
        title: String,
        totalTokens: Int,
        includedTokens: Int,
        status: ContextPackSectionStatus,
        note: String? = nil
    ) {
        self.slug = slug
        self.title = title
        self.totalTokens = totalTokens
        self.includedTokens = includedTokens
        self.status = status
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

    public init(
        projectSlug: String,
        projectName: String,
        budgetTokens: Int,
        usedTokens: Int,
        markdown: String,
        manifest: [ContextPackManifestEntry]
    ) {
        self.projectSlug = projectSlug
        self.projectName = projectName
        self.budgetTokens = budgetTokens
        self.usedTokens = usedTokens
        self.markdown = markdown
        self.manifest = manifest
    }
}

public struct ContextPackBuilder: Sendable {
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
        builtAt: Date = Date()
    ) -> ContextPack {
        let budget = max(0, budgetOverride ?? config.contextPack.budget)
        let includeSpecs = (includeOverride ?? config.contextPack.include).map(ContextPackInclude.parse)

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
        var remaining = max(0, budget - estimator.estimate(header) - reserve)

        var bodyBlocks: [String] = [header]
        var manifest: [ContextPackManifestEntry] = []
        var budgetExhausted = false

        var includedSlugs = Set<String>()

        for spec in includeSpecs {
            guard let section = sections[spec.slug] else { continue }
            includedSlugs.insert(spec.slug)

            let fullBody = stripRedundantLeadingHeading(from: section.content, title: section.title)
            let fullSectionBlock = formatSectionBlock(title: section.title, slug: section.slug, body: fullBody)
            let totalSectionTokens = estimator.estimate("\n" + fullSectionBlock)

            let preparedContent: String
            var sliceNote: String?
            if section.style == .log {
                let (_, entries) = SectionOperations.parseLogEntries(from: section.content)
                preparedContent = SectionOperations.newestLogMarkdown(from: section.content, limit: spec.lastCount)
                if let limit = spec.lastCount, entries.count > limit {
                    sliceNote = "last \(limit) of \(entries.count) entries"
                }
            } else {
                preparedContent = section.content
            }

            let preparedBody = stripRedundantLeadingHeading(from: preparedContent, title: section.title)
            let sectionHeader = "## \(section.title) (`\(section.slug)`)\n\n"
            let preparedBlock = formatSectionBlock(title: section.title, slug: section.slug, body: preparedBody)
            let preparedTokens = estimator.estimate("\n" + preparedBlock)
            let manifestTotalTokens = max(totalSectionTokens, preparedTokens)

            if budgetExhausted || remaining <= 0 {
                manifest.append(ContextPackManifestEntry(
                    slug: section.slug,
                    title: section.title,
                    totalTokens: manifestTotalTokens,
                    includedTokens: 0,
                    status: .skipped
                ))
                continue
            }

            if preparedTokens <= remaining {
                bodyBlocks.append(preparedBlock)
                remaining -= preparedTokens
                manifest.append(ContextPackManifestEntry(
                    slug: section.slug,
                    title: section.title,
                    totalTokens: manifestTotalTokens,
                    includedTokens: preparedTokens,
                    status: .included,
                    note: sliceNote
                ))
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
                    manifest.append(ContextPackManifestEntry(
                        slug: section.slug,
                        title: section.title,
                        totalTokens: manifestTotalTokens,
                        includedTokens: used,
                        status: .cut,
                        note: sliceNote
                    ))
                } else {
                    manifest.append(ContextPackManifestEntry(
                        slug: section.slug,
                        title: section.title,
                        totalTokens: manifestTotalTokens,
                        includedTokens: 0,
                        status: .skipped
                    ))
                }
            }
        }

        // Also list any project sections not in the recipe as skipped so the agent knows they exist.
        for def in config.sections where !includedSlugs.contains(def.slug) {
            let totalTokens: Int
            if let section = sections[def.slug] {
                let fullBody = stripRedundantLeadingHeading(from: section.content, title: section.title)
                let block = formatSectionBlock(title: section.title, slug: section.slug, body: fullBody)
                totalTokens = estimator.estimate("\n" + block)
            } else {
                totalTokens = 0
            }
            manifest.append(ContextPackManifestEntry(
                slug: def.slug,
                title: def.title,
                totalTokens: totalTokens,
                includedTokens: 0,
                status: .skipped
            ))
        }

        var manifestBlock = "---\n### Context Pack Manifest\n"
        for entry in manifest {
            let noteSuffix = entry.note.map { " — \($0)" } ?? ""
            manifestBlock += "- `\(entry.slug)` (\(entry.title)): \(entry.status.rawValue) (~\(entry.includedTokens)/\(entry.totalTokens) tokens\(noteSuffix))\n"
        }
        let body = bodyBlocks.joined(separator: "\n")
        var fullMarkdown = body + "\n" + manifestBlock
        if estimator.estimate(fullMarkdown) > budget {
            let compact = manifest.map { "- \($0.slug): \($0.status.rawValue)\n" }.joined()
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
            manifest: manifest
        )
    }

    private func stripRedundantLeadingHeading(from content: String, title: String) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lines = trimmed.components(separatedBy: "\n")
        if let first = lines.first, first.hasPrefix("# ") {
            let heading = first.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if heading.caseInsensitiveCompare(title.trimmingCharacters(in: .whitespaces)) == .orderedSame {
                return lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    private func formatSectionBlock(title: String, slug: String, body: String) -> String {
        if body.isEmpty {
            return "## \(title) (`\(slug)`)\n"
        }
        return "## \(title) (`\(slug)`)\n\n" + body + "\n"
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
