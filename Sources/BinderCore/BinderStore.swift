import Foundation

public struct ProjectSummary: Sendable, Equatable {
    public var slug: String
    public var name: String
    public var description: String
    public var repo: String?
    public var sectionCount: Int
    public var inboxCount: Int
    public var totalTokens: Int

    public init(
        slug: String,
        name: String,
        description: String,
        repo: String?,
        sectionCount: Int,
        inboxCount: Int,
        totalTokens: Int
    ) {
        self.slug = slug
        self.name = name
        self.description = description
        self.repo = repo
        self.sectionCount = sectionCount
        self.inboxCount = inboxCount
        self.totalTokens = totalTokens
    }
}

/// Manages the on-disk Binder root (`~/Binder/` by default).
public final class BinderStore: Sendable {
    public static let copySizeLimitBytes: Int64 = 50 * 1024 * 1024 // 50 MB

    public let rootURL: URL
    public let estimator: TokenEstimator

    public init(rootURL: URL? = nil, estimator: TokenEstimator = TokenEstimator()) {
        if let rootURL {
            self.rootURL = rootURL.standardizedFileURL
        } else {
            self.rootURL = BinderUtilities.expandPath("~/Binder")
        }
        self.estimator = estimator
    }

    public var binderMetaURL: URL { rootURL.appendingPathComponent(".binder", isDirectory: true) }
    public var proposalsURL: URL { binderMetaURL.appendingPathComponent("proposals", isDirectory: true) }
    public var appLockURL: URL { binderMetaURL.appendingPathComponent("app.lock") }
    public var indexSQLiteURL: URL { binderMetaURL.appendingPathComponent("index.sqlite") }

    public func projectURL(for slug: String) -> URL {
        rootURL.appendingPathComponent(slug, isDirectory: true)
    }

    public func projectConfigURL(for slug: String) -> URL {
        projectURL(for: slug).appendingPathComponent("project.yaml")
    }

    public func sectionsURL(for slug: String) -> URL {
        projectURL(for: slug).appendingPathComponent("sections", isDirectory: true)
    }

    public func sectionFileURL(project: String, section: String) -> URL {
        sectionsURL(for: project).appendingPathComponent("\(section).md")
    }

    public func inboxURL(for slug: String) -> URL {
        projectURL(for: slug).appendingPathComponent("inbox", isDirectory: true)
    }

    public func archiveURL(for slug: String) -> URL {
        projectURL(for: slug).appendingPathComponent("archive", isDirectory: true)
    }

    public func filesURL(for slug: String) -> URL {
        projectURL(for: slug).appendingPathComponent("files", isDirectory: true)
    }

    /// Ensures `~/Binder/`, `.binder/proposals/`, `.gitignore`, and `.git/` exist.
    public func initializeIfNeeded() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: proposalsURL, withIntermediateDirectories: true)

        let gitignoreURL = rootURL.appendingPathComponent(".gitignore")
        if !fm.fileExists(atPath: gitignoreURL.path) {
            let content = ".binder/\n.DS_Store\n"
            try BinderUtilities.writeAtomically(Data(content.utf8), to: gitignoreURL)
        }

        let git = GitRepository(rootURL: rootURL)
        try git.initializeIfNeeded()
    }

    // MARK: - Projects

    @discardableResult
    public func createProject(
        slug rawSlug: String? = nil,
        name: String,
        description: String = "",
        repo: String? = nil
    ) throws -> (slug: String, config: ProjectConfig, touchedPaths: [String]) {
        try initializeIfNeeded()
        let slug = rawSlug.map(BinderUtilities.slugify) ?? BinderUtilities.slugify(name)
        let projURL = projectURL(for: slug)
        let fm = FileManager.default
        if fm.fileExists(atPath: projURL.path) {
            throw BinderError.projectAlreadyExists(slug)
        }

        try fm.createDirectory(at: sectionsURL(for: slug), withIntermediateDirectories: true)
        try fm.createDirectory(at: inboxURL(for: slug), withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveURL(for: slug), withIntermediateDirectories: true)
        try fm.createDirectory(at: filesURL(for: slug), withIntermediateDirectories: true)

        let config = ProjectConfig(name: name, description: description, repo: repo)
        let yaml = try config.encodeToYAML()
        try BinderUtilities.writeAtomically(Data(yaml.utf8), to: projectConfigURL(for: slug))

        var touched = ["\(slug)/project.yaml"]
        for section in config.sections {
            let initialContent = "# \(section.title)\n"
            try BinderUtilities.writeAtomically(
                Data(initialContent.utf8),
                to: sectionFileURL(project: slug, section: section.slug)
            )
            touched.append("\(slug)/sections/\(section.slug).md")
        }

        return (slug, config, touched)
    }

    public func loadProjectConfig(slug: String) throws -> ProjectConfig {
        try BinderUtilities.validateIdentifier(slug, kind: "project")
        let url = projectConfigURL(for: slug)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BinderError.projectNotFound(slug)
        }
        let yaml = try String(contentsOf: url, encoding: .utf8)
        return try ProjectConfig.decode(fromYAML: yaml)
    }

    public func saveProjectConfig(_ config: ProjectConfig, slug: String) throws -> String {
        try BinderUtilities.validateIdentifier(slug, kind: "project")
        let yaml = try config.encodeToYAML()
        try BinderUtilities.writeAtomically(Data(yaml.utf8), to: projectConfigURL(for: slug))
        return "\(slug)/project.yaml"
    }

    public func deleteProject(slug: String) throws -> [String] {
        try BinderUtilities.validateIdentifier(slug, kind: "project")
        let url = projectURL(for: slug)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BinderError.projectNotFound(slug)
        }
        try FileManager.default.removeItem(at: url)
        return [slug]
    }

    public func listProjectSlugs() throws -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path) else { return [] }
        let items = try fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey])
        return items.compactMap { url -> String? in
            let name = url.lastPathComponent
            guard !name.hasPrefix(".") else { return nil }
            let configPath = url.appendingPathComponent("project.yaml").path
            return fm.fileExists(atPath: configPath) ? name : nil
        }.sorted()
    }

    public func listProjects() throws -> [ProjectSummary] {
        let slugs = try listProjectSlugs()
        return try slugs.map { slug in
            let config = try loadProjectConfig(slug: slug)
            let inbox = try listInbox(project: slug)
            let sections = try readAllSections(project: slug, config: config)
            let sectionTokens = sections.values.reduce(0) { $0 + $1.estimatedTokens }
            let inboxTokens = inbox.reduce(0) { $0 + $1.tokens }
            return ProjectSummary(
                slug: slug,
                name: config.name,
                description: config.description,
                repo: config.repo,
                sectionCount: config.sections.count,
                inboxCount: inbox.count,
                totalTokens: sectionTokens + inboxTokens
            )
        }
    }

    /// Resolves a project slug by matching `workingDirectory` (walking up parent directories to any git root)
    /// against each project's `repo` field in `project.yaml`.
    public func detectProject(forWorkingDirectory workingDirectory: URL) throws -> String? {
        let candidateDir = workingDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let slugs = try listProjectSlugs()

        // Map standardized repo URL -> project slug
        var repoMap: [(url: URL, slug: String)] = []
        for slug in slugs {
            let config = try loadProjectConfig(slug: slug)
            if let repo = config.repo, !repo.isEmpty {
                let expanded = BinderUtilities.expandPath(repo).resolvingSymlinksInPath()
                repoMap.append((expanded, slug))
            }
        }
        guard !repoMap.isEmpty else { return nil }

        // Walk up from candidateDir toward filesystem root; stop after checking the enclosing git root if found.
        var current = candidateDir
        let fm = FileManager.default
        while true {
            if let match = repoMap.first(where: { $0.url.path == current.path }) {
                return match.slug
            }
            if fm.fileExists(atPath: current.appendingPathComponent(".git").path) {
                break
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return nil
    }

    // MARK: - Clips

    /// Generates an 8-character clip ID guaranteed not to collide with any existing inbox/archive clip in the project.
    public func generateUniqueClipID(project slug: String, avoiding extra: Set<String> = []) -> String {
        var used = extra
        let fm = FileManager.default
        for dir in [inboxURL(for: slug), archiveURL(for: slug)] {
            if let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for u in urls where u.pathExtension == "md" {
                    let stem = u.deletingPathExtension().lastPathComponent
                    if let dash = stem.lastIndex(of: "-") {
                        used.insert(String(stem[stem.index(after: dash)...]))
                    }
                }
            }
        }
        for _ in 0..<16 {
            let candidate = BinderUtilities.generateShortID(length: 8)
            if !used.contains(candidate) {
                return candidate
            }
        }
        return String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    @discardableResult
    public func addTextClip(
        project slug: String,
        text: String,
        sourceApp: String? = nil,
        sourceTitle: String? = nil,
        sourceURL: String? = nil,
        note: String? = nil,
        captured: Date = Date(),
        id: String? = nil
    ) throws -> (clip: Clip, relativePath: String) {
        _ = try loadProjectConfig(slug: slug)
        let clipID = id ?? generateUniqueClipID(project: slug)
        try BinderUtilities.validateIdentifier(clipID, kind: "clip")
        let tokens = estimator.estimate(text)
        let clip = Clip(
            id: clipID,
            captured: captured,
            sourceApp: sourceApp,
            sourceTitle: sourceTitle,
            sourceURL: sourceURL,
            kind: .text,
            file: nil,
            tokens: tokens,
            tokensExact: false,
            note: note,
            body: text
        )
        let serialized = try clip.serialize()
        let dest = inboxURL(for: slug).appendingPathComponent(clip.filename)
        try BinderUtilities.writeAtomically(Data(serialized.utf8), to: dest)
        return (clip, "\(slug)/inbox/\(clip.filename)")
    }

    @discardableResult
    public func addFileClip(
        project slug: String,
        sourceFileURL: URL,
        note: String? = nil,
        captured: Date = Date(),
        id: String? = nil
    ) throws -> (clip: Clip, touchedPaths: [String]) {
        _ = try loadProjectConfig(slug: slug)
        let clipID = id ?? generateUniqueClipID(project: slug)
        try BinderUtilities.validateIdentifier(clipID, kind: "clip")
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: sourceFileURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        var touched: [String] = []
        let storedFileRef: String
        if size <= Self.copySizeLimitBytes {
            let destName = "\(clipID)-\(sourceFileURL.lastPathComponent)"
            let destURL = filesURL(for: slug).appendingPathComponent(destName)
            try fm.createDirectory(at: filesURL(for: slug), withIntermediateDirectories: true)
            try fm.copyItem(at: sourceFileURL, to: destURL)
            storedFileRef = "files/\(destName)"
            touched.append("\(slug)/\(storedFileRef)")
        } else {
            // Files over 50 MB are linked by path instead of copied.
            storedFileRef = sourceFileURL.standardizedFileURL.path
        }

        let body = "Attached file: \(sourceFileURL.lastPathComponent)\n"
        let clip = Clip(
            id: clipID,
            captured: captured,
            sourceApp: "Finder",
            sourceTitle: sourceFileURL.lastPathComponent,
            sourceURL: nil,
            kind: .file,
            file: storedFileRef,
            tokens: estimator.estimate(body),
            tokensExact: false,
            note: note,
            body: body
        )
        let serialized = try clip.serialize()
        let clipDest = inboxURL(for: slug).appendingPathComponent(clip.filename)
        try BinderUtilities.writeAtomically(Data(serialized.utf8), to: clipDest)
        touched.append("\(slug)/inbox/\(clip.filename)")
        return (clip, touched)
    }

    /// Updates a clip's stored token count (e.g., after an opt-in precise Anthropic API count).
    @discardableResult
    public func updateClipTokens(project slug: String, clipID: String, tokens: Int, exact: Bool) throws -> String {
        let (url, inArchive) = try findClipURL(project: slug, clipID: clipID, includeArchive: true)
        var clip = try Clip.parse(from: String(contentsOf: url, encoding: .utf8))
        clip.tokens = tokens
        clip.tokensExact = exact
        let serialized = try clip.serialize()
        try BinderUtilities.writeAtomically(Data(serialized.utf8), to: url)
        let folder = inArchive ? "archive" : "inbox"
        return "\(slug)/\(folder)/\(url.lastPathComponent)"
    }

    public func listInbox(project slug: String) throws -> [Clip] {
        try BinderUtilities.validateIdentifier(slug, kind: "project")
        return try listClips(in: inboxURL(for: slug))
    }

    public func listArchive(project slug: String) throws -> [Clip] {
        try BinderUtilities.validateIdentifier(slug, kind: "project")
        return try listClips(in: archiveURL(for: slug))
    }

    private func listClips(in directory: URL) throws -> [Clip] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
        var clips: [Clip] = []
        for url in urls {
            // Skip malformed clip files so one corrupt file never breaks the project or MCP server.
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  let clip = try? Clip.parse(from: text) else {
                continue
            }
            clips.append(clip)
        }
        return clips.sorted { $0.captured > $1.captured }
    }

    public func findClipURL(project slug: String, clipID: String, includeArchive: Bool = true) throws -> (url: URL, inArchive: Bool) {
        try BinderUtilities.validateIdentifier(slug, kind: "project")
        try BinderUtilities.validateIdentifier(clipID, kind: "clip")
        let fm = FileManager.default
        let suffix = "-\(clipID).md"

        if let inboxItems = try? fm.contentsOfDirectory(at: inboxURL(for: slug), includingPropertiesForKeys: nil),
           let match = inboxItems.first(where: { $0.lastPathComponent.hasSuffix(suffix) }) {
            return (match, false)
        }
        if includeArchive,
           let archiveItems = try? fm.contentsOfDirectory(at: archiveURL(for: slug), includingPropertiesForKeys: nil),
           let match = archiveItems.first(where: { $0.lastPathComponent.hasSuffix(suffix) }) {
            return (match, true)
        }
        throw BinderError.clipNotFound(project: slug, clipID: clipID)
    }

    public func readClip(project slug: String, clipID: String) throws -> Clip {
        let (url, _) = try findClipURL(project: slug, clipID: clipID, includeArchive: true)
        let text = try String(contentsOf: url, encoding: .utf8)
        return try Clip.parse(from: text)
    }

    /// Files an inbox clip into a section (appending or prepending with `<!-- clip:<id> -->`) and moves the clip to `archive/`.
    public func fileClip(project slug: String, clipID: String, intoSection sectionSlug: String, position: String? = nil) throws -> [String] {
        try BinderUtilities.validateIdentifier(sectionSlug, kind: "section")
        let (clipURL, inArchive) = try findClipURL(project: slug, clipID: clipID, includeArchive: false)
        guard !inArchive else {
            throw BinderError.clipNotFound(project: slug, clipID: clipID)
        }
        let clip = try Clip.parse(from: String(contentsOf: clipURL, encoding: .utf8))
        let section = try readSection(project: slug, section: sectionSlug)
        let updated = SectionOperations.appendClip(clip, to: section.content, position: position)

        let sectionURL = sectionFileURL(project: slug, section: sectionSlug)
        try BinderUtilities.writeAtomically(Data(updated.utf8), to: sectionURL)

        let archiveDest = archiveURL(for: slug).appendingPathComponent(clipURL.lastPathComponent)
        try FileManager.default.createDirectory(at: archiveURL(for: slug), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: clipURL, to: archiveDest)

        return [
            "\(slug)/sections/\(sectionSlug).md",
            "\(slug)/inbox/\(clipURL.lastPathComponent)",
            "\(slug)/archive/\(clipURL.lastPathComponent)"
        ]
    }

    /// Moves one or more inbox clips to `archive/` without modifying any section.
    public func archiveClips(project slug: String, clipIDs: [String]) throws -> [String] {
        var touched: [String] = []
        let fm = FileManager.default
        try fm.createDirectory(at: archiveURL(for: slug), withIntermediateDirectories: true)
        for clipID in clipIDs {
            let (clipURL, _) = try findClipURL(project: slug, clipID: clipID, includeArchive: false)
            let dest = archiveURL(for: slug).appendingPathComponent(clipURL.lastPathComponent)
            try fm.moveItem(at: clipURL, to: dest)
            touched.append("\(slug)/inbox/\(clipURL.lastPathComponent)")
            touched.append("\(slug)/archive/\(clipURL.lastPathComponent)")
        }
        return touched
    }

    // MARK: - Sections

    public func readSection(project slug: String, section sectionSlug: String) throws -> SectionContent {
        try BinderUtilities.validateIdentifier(sectionSlug, kind: "section")
        let config = try loadProjectConfig(slug: slug)
        guard let def = config.sections.first(where: { $0.slug == sectionSlug }) else {
            throw BinderError.sectionNotFound(project: slug, section: sectionSlug)
        }
        return try readSectionFile(project: slug, definition: def)
    }

    private func readSectionFile(project slug: String, definition def: SectionDefinition) throws -> SectionContent {
        let sectionSlug = def.slug
        try BinderUtilities.validateIdentifier(sectionSlug, kind: "section")
        let url = sectionFileURL(project: slug, section: sectionSlug)
        let content: String
        if FileManager.default.fileExists(atPath: url.path) {
            content = try String(contentsOf: url, encoding: .utf8)
        } else {
            content = ""
        }
        return SectionContent(
            slug: def.slug,
            title: def.title,
            style: def.effectiveStyle,
            content: content,
            estimatedTokens: estimator.estimate(content)
        )
    }

    public func readAllSections(project slug: String) throws -> [String: SectionContent] {
        try readAllSections(project: slug, config: loadProjectConfig(slug: slug))
    }

    package func readAllSections(project slug: String, config: ProjectConfig) throws -> [String: SectionContent] {
        try BinderUtilities.validateIdentifier(slug, kind: "project")
        var map: [String: SectionContent] = [:]
        for def in config.sections {
            map[def.slug] = try readSectionFile(project: slug, definition: def)
        }
        return map
    }

    public func updateSection(
        project slug: String,
        section sectionSlug: String,
        baseVersion: String,
        newContent: String? = nil,
        edits: [SectionEdit]? = nil
    ) throws -> String {
        let current = try readSection(project: slug, section: sectionSlug)
        guard current.baseVersion == baseVersion else {
            throw BinderError.staleVersion(section: sectionSlug, expected: baseVersion, actual: current.baseVersion)
        }

        let updated: String
        if let newContent {
            updated = newContent
        } else if let edits {
            updated = try SectionOperations.applyEdits(edits, to: current.content, sectionSlug: sectionSlug)
        } else {
            throw BinderError.invalidOperation("update_section requires either 'content' or 'edits'")
        }

        let url = sectionFileURL(project: slug, section: sectionSlug)
        try BinderUtilities.writeAtomically(Data(updated.utf8), to: url)
        return "\(slug)/sections/\(sectionSlug).md"
    }

    public func createSection(
        project slug: String,
        title: String,
        slug customSlug: String? = nil,
        style: SectionStyle? = nil,
        after afterSlug: String? = nil
    ) throws -> (definition: SectionDefinition, touchedPaths: [String]) {
        var config = try loadProjectConfig(slug: slug)
        let sectionSlug = customSlug.map(BinderUtilities.slugify) ?? BinderUtilities.slugify(title)
        if config.sections.contains(where: { $0.slug == sectionSlug }) {
            throw BinderError.sectionAlreadyExists(project: slug, section: sectionSlug)
        }

        let def = SectionDefinition(slug: sectionSlug, title: title, style: style)
        if let afterSlug, let idx = config.sections.firstIndex(where: { $0.slug == afterSlug }) {
            config.sections.insert(def, at: config.sections.index(after: idx))
        } else {
            config.sections.append(def)
        }

        let configPath = try saveProjectConfig(config, slug: slug)
        let fileURL = sectionFileURL(project: slug, section: sectionSlug)
        try BinderUtilities.writeAtomically(Data("# \(title)\n".utf8), to: fileURL)
        return (def, [configPath, "\(slug)/sections/\(sectionSlug).md"])
    }

    public func reorderSections(project slug: String, order: [String]) throws -> String {
        var config = try loadProjectConfig(slug: slug)
        let bySlug = Dictionary(uniqueKeysWithValues: config.sections.map { ($0.slug, $0) })
        var reordered: [SectionDefinition] = []
        for s in order {
            if let def = bySlug[s] {
                reordered.append(def)
            }
        }
        // Append any existing sections omitted from `order` so nothing is silently lost.
        let orderedSet = Set(reordered.map(\.slug))
        for def in config.sections where !orderedSet.contains(def.slug) {
            reordered.append(def)
        }
        config.sections = reordered
        return try saveProjectConfig(config, slug: slug)
    }

    public func renameSection(project slug: String, section sectionSlug: String, newTitle: String) throws -> String {
        var config = try loadProjectConfig(slug: slug)
        guard let idx = config.sections.firstIndex(where: { $0.slug == sectionSlug }) else {
            throw BinderError.sectionNotFound(project: slug, section: sectionSlug)
        }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BinderError.invalidOperation("Section title cannot be empty")
        }
        config.sections[idx].title = trimmed
        return try saveProjectConfig(config, slug: slug)
    }

    public func deleteSection(project slug: String, section sectionSlug: String, baseVersion: String) throws -> [String] {
        var config = try loadProjectConfig(slug: slug)
        let current = try readSection(project: slug, section: sectionSlug)
        guard current.baseVersion == baseVersion else {
            throw BinderError.staleVersion(section: sectionSlug, expected: baseVersion, actual: current.baseVersion)
        }
        config.sections.removeAll { $0.slug == sectionSlug }
        let configPath = try saveProjectConfig(config, slug: slug)
        let fileURL = sectionFileURL(project: slug, section: sectionSlug)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        return [configPath, "\(slug)/sections/\(sectionSlug).md"]
    }

    public func deleteClip(project slug: String, clipID: String) throws -> [String] {
        let (url, inArchive) = try findClipURL(project: slug, clipID: clipID, includeArchive: true)
        try FileManager.default.removeItem(at: url)
        let folder = inArchive ? "archive" : "inbox"
        return ["\(slug)/\(folder)/\(url.lastPathComponent)"]
    }

    // MARK: - Context Pack

    public func buildContextPack(
        project slug: String,
        budgetOverride: Int? = nil,
        includeOverride: [String]? = nil,
        builtAt: Date = Date()
    ) throws -> ContextPack {
        let config = try loadProjectConfig(slug: slug)
        let sections = try readAllSections(project: slug, config: config)
        let builder = ContextPackBuilder(estimator: estimator)
        return builder.build(
            projectSlug: slug,
            config: config,
            sections: sections,
            budgetOverride: budgetOverride,
            includeOverride: includeOverride,
            builtAt: builtAt
        )
    }
}
