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

    public init(
        slug: String,
        title: String,
        totalTokens: Int,
        includedTokens: Int,
        status: ContextPackSectionStatus
    ) {
        self.slug = slug
        self.title = title
        self.totalTokens = totalTokens
        self.includedTokens = includedTokens
        self.status = status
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
        let budget = max(100, budgetOverride ?? config.contextPack.budget)
        let includeSpecs = (includeOverride ?? config.contextPack.include).map(ContextPackInclude.parse)

        var header = "# \(config.name)\n"
        if !config.description.isEmpty {
            header += "\(config.description)\n"
        }
        header += "_Context pack built \(BinderUtilities.formatISO8601(builtAt)) · Budget: ~\(budget) tokens_\n"

        // Reserve a small allowance for the manifest footer so the total stays within budget.
        let manifestReserve = 120
        var remaining = max(0, budget - estimator.estimate(header) - manifestReserve)

        var bodyBlocks: [String] = [header]
        var manifest: [ContextPackManifestEntry] = []
        var budgetExhausted = false

        var includedSlugs = Set<String>()

        for spec in includeSpecs {
            guard let section = sections[spec.slug] else { continue }
            includedSlugs.insert(spec.slug)

            let preparedContent: String
            if section.style == .log {
                preparedContent = SectionOperations.newestLogMarkdown(from: section.content, limit: spec.lastCount)
            } else {
                preparedContent = section.content
            }

            let sectionHeader = "## \(section.title) (`\(section.slug)`)\n\n"
            let fullBlock = sectionHeader + preparedContent.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            let fullTokens = estimator.estimate(fullBlock)

            if budgetExhausted || remaining <= 0 {
                manifest.append(ContextPackManifestEntry(
                    slug: section.slug,
                    title: section.title,
                    totalTokens: fullTokens,
                    includedTokens: 0,
                    status: .skipped
                ))
                continue
            }

            if fullTokens <= remaining {
                bodyBlocks.append(fullBlock)
                remaining -= fullTokens
                manifest.append(ContextPackManifestEntry(
                    slug: section.slug,
                    title: section.title,
                    totalTokens: fullTokens,
                    includedTokens: fullTokens,
                    status: .included
                ))
            } else {
                // Cut at a paragraph boundary for the first section that exceeds remaining budget.
                let truncated = truncateAtParagraphBoundary(
                    header: sectionHeader,
                    content: preparedContent,
                    maxTokens: remaining
                )
                budgetExhausted = true
                if let truncated {
                    let used = estimator.estimate(truncated)
                    bodyBlocks.append(truncated)
                    remaining = max(0, remaining - used)
                    manifest.append(ContextPackManifestEntry(
                        slug: section.slug,
                        title: section.title,
                        totalTokens: fullTokens,
                        includedTokens: used,
                        status: .cut
                    ))
                } else {
                    manifest.append(ContextPackManifestEntry(
                        slug: section.slug,
                        title: section.title,
                        totalTokens: fullTokens,
                        includedTokens: 0,
                        status: .skipped
                    ))
                }
            }
        }

        // Also list any project sections not in the recipe as skipped so the agent knows they exist.
        for def in config.sections where !includedSlugs.contains(def.slug) {
            let totalTokens = sections[def.slug]?.estimatedTokens ?? 0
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
            manifestBlock += "- `\(entry.slug)` (\(entry.title)): \(entry.status.rawValue) (~\(entry.includedTokens)/\(entry.totalTokens) tokens)\n"
        }
        bodyBlocks.append(manifestBlock)

        let fullMarkdown = bodyBlocks.joined(separator: "\n")
        return ContextPack(
            projectSlug: projectSlug,
            projectName: config.name,
            budgetTokens: budget,
            usedTokens: estimator.estimate(fullMarkdown),
            markdown: fullMarkdown,
            manifest: manifest
        )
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
                break
            }
        }

        guard !kept.isEmpty else { return nil }
        return header + kept.joined(separator: "\n\n") + footer
    }
}
