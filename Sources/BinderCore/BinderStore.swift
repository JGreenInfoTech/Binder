import Foundation

public struct ProjectSectionSummary: Codable, Sendable, Equatable {
    public var slug: String
    public var title: String
    public var style: SectionStyle
    public var purpose: String?
    public var estimatedTokens: Int
    public var baseVersion: String

    public init(
        slug: String,
        title: String,
        style: SectionStyle,
        purpose: String? = nil,
        estimatedTokens: Int,
        baseVersion: String
    ) {
        self.slug = slug
        self.title = title
        self.style = style
        self.purpose = purpose
        self.estimatedTokens = estimatedTokens
        self.baseVersion = baseVersion
    }
}

public struct ProjectSummary: Sendable, Equatable {
    public var slug: String
    public var name: String
    public var description: String
    public var repo: String?
    public var sectionCount: Int
    public var sections: [SectionDefinition] = []
    public var sectionSummaries: [ProjectSectionSummary] = []
    public var inboxCount: Int
    public var totalTokens: Int
    public var defaultRecipe: ContextPackRecipe
    public var contextPresets: [String: ContextPackRecipe] = [:]
    public var dueItems: [DueReminderItem] = []

    public var atOrPastDueItems: [DueReminderItem] {
        dueItems.filter(\.isAtOrPastDue)
    }

    public var blockingDueItems: [DueReminderItem] {
        dueItems.filter(\.isBlocking)
    }

    public init(
        slug: String,
        name: String,
        description: String,
        repo: String?,
        sectionCount: Int,
        sections: [SectionDefinition] = [],
        sectionSummaries: [ProjectSectionSummary] = [],
        inboxCount: Int,
        totalTokens: Int,
        defaultRecipe: ContextPackRecipe = ContextPackRecipe(),
        contextPresets: [String: ContextPackRecipe] = [:],
        dueItems: [DueReminderItem] = []
    ) {
        self.slug = slug
        self.name = name
        self.description = description
        self.repo = repo
        self.sectionCount = sectionCount
        self.sections = sections
        self.sectionSummaries = sectionSummaries
        self.inboxCount = inboxCount
        self.totalTokens = totalTokens
        self.defaultRecipe = defaultRecipe
        self.contextPresets = contextPresets
        self.dueItems = dueItems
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

    public func listProjects(
        referenceDate: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> [ProjectSummary] {
        let slugs = try listProjectSlugs()
        return try slugs.map { slug in
            let config = try loadProjectConfig(slug: slug)
            let inbox = try listInbox(project: slug)
            let sections = try readAllSections(project: slug, config: config)
            let sectionTokens = sections.values.reduce(0) { $0 + $1.estimatedTokens }
            let inboxTokens = inbox.reduce(0) { $0 + ($1.contentTokens ?? 0) }
            let summaries: [ProjectSectionSummary] = config.sections.map { def in
                let loaded = sections[def.slug]
                return ProjectSectionSummary(
                    slug: def.slug,
                    title: def.title,
                    style: def.effectiveStyle,
                    purpose: def.normalizedPurpose,
                    estimatedTokens: loaded?.estimatedTokens ?? 0,
                    baseVersion: loaded?.baseVersion ?? BinderUtilities.versionHash(for: "")
                )
            }
            let dueItems = ContextPackBuilder.scanDueReminders(
                config: config,
                sections: sections,
                referenceDate: referenceDate,
                lookaheadDays: ContextPackBuilder.defaultDueLookaheadDays,
                timeZone: timeZone
            )
            return ProjectSummary(
                slug: slug,
                name: config.name,
                description: config.description,
                repo: config.repo,
                sectionCount: config.sections.count,
                sections: config.sections,
                sectionSummaries: summaries,
                inboxCount: inbox.count,
                totalTokens: sectionTokens + inboxTokens,
                defaultRecipe: config.contextPack,
                contextPresets: config.contextPresets,
                dueItems: dueItems
            )
        }
    }

    public func scanDueItems(
        project slug: String,
        lookaheadDays: Int = ContextPackBuilder.defaultDueLookaheadDays,
        referenceDate: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> [DueReminderItem] {
        let config = try loadProjectConfig(slug: slug)
        let sections = try readAllSections(project: slug, config: config)
        return ContextPackBuilder.scanDueReminders(
            config: config,
            sections: sections,
            referenceDate: referenceDate,
            lookaheadDays: lookaheadDays,
            timeZone: timeZone
        )
    }

    /// Resolves a project slug by matching `workingDirectory` (walking up parent directories to any git root)
    /// against each project's `repo` field in `project.yaml` (supporting both local directory paths and Git remote URLs).
    public func detectProject(forWorkingDirectory workingDirectory: URL) throws -> String? {
        let candidateDir = workingDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let slugs = try listProjectSlugs()

        var localRepoMap: [(url: URL, slug: String)] = []
        var remoteRepoMap: [(remoteKey: String, slug: String)] = []
        for slug in slugs {
            let config = try loadProjectConfig(slug: slug)
            if let repo = config.repo?.trimmingCharacters(in: .whitespacesAndNewlines), !repo.isEmpty {
                if let remoteKey = Self.normalizeGitRemoteKey(repo) {
                    remoteRepoMap.append((remoteKey, slug))
                } else {
                    let expanded = BinderUtilities.expandPath(repo).resolvingSymlinksInPath()
                    localRepoMap.append((expanded, slug))
                }
            }
        }
        guard !localRepoMap.isEmpty || !remoteRepoMap.isEmpty else { return nil }

        // Walk up from candidateDir toward filesystem root; stop after checking the enclosing git root if found.
        var current = candidateDir
        let fm = FileManager.default
        while true {
            if let match = localRepoMap.first(where: { $0.url.path == current.path }) {
                return match.slug
            }
            let dotGitURL = current.appendingPathComponent(".git")
            if fm.fileExists(atPath: dotGitURL.path) {
                if !remoteRepoMap.isEmpty {
                    let localRemotes = Self.readNormalizedGitRemotes(atDotGit: dotGitURL)
                    if let match = remoteRepoMap.first(where: { localRemotes.contains($0.remoteKey) }) {
                        return match.slug
                    }
                }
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

    private static func normalizeGitRemoteKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        var hostAndPath: String?

        if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("ssh://") || lower.hasPrefix("git://") {
            if let comps = URLComponents(string: trimmed), let host = comps.host, !host.isEmpty {
                hostAndPath = host + comps.path
            }
        } else if lower.hasPrefix("git@"), let colonIdx = trimmed.firstIndex(of: ":") {
            let hostStart = trimmed.index(trimmed.startIndex, offsetBy: 4)
            let host = String(trimmed[hostStart..<colonIdx])
            let path = String(trimmed[trimmed.index(after: colonIdx)...])
            if !host.isEmpty && !path.isEmpty {
                hostAndPath = host + "/" + path
            }
        }

        guard var normalized = hostAndPath?.lowercased() else { return nil }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        if normalized.hasSuffix(".git") {
            normalized = String(normalized.dropLast(4))
        }
        while normalized.contains("//") {
            normalized = normalized.replacingOccurrences(of: "//", with: "/")
        }
        return normalized.isEmpty ? nil : normalized
    }

    private static func readNormalizedGitRemotes(atDotGit dotGitURL: URL) -> Set<String> {
        let fm = FileManager.default
        var gitDir = dotGitURL
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dotGitURL.path, isDirectory: &isDir), !isDir.boolValue,
           let pointer = try? String(contentsOf: dotGitURL, encoding: .utf8) {
            for line in pointer.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("gitdir:") {
                    let rawDir = t.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                    gitDir = URL(fileURLWithPath: rawDir, relativeTo: dotGitURL.deletingLastPathComponent()).standardizedFileURL
                    break
                }
            }
        }

        var configURLs = [gitDir.appendingPathComponent("config")]
        let commondirFile = gitDir.appendingPathComponent("commondir")
        if let commonRel = (try? String(contentsOf: commondirFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !commonRel.isEmpty {
            let commonDir = URL(fileURLWithPath: commonRel, relativeTo: gitDir).standardizedFileURL
            configURLs.append(commonDir.appendingPathComponent("config"))
        }

        var keys = Set<String>()
        for cfgURL in configURLs {
            guard let text = try? String(contentsOf: cfgURL, encoding: .utf8) else { continue }
            for line in text.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.lowercased().hasPrefix("url"),
                      let eq = trimmed.firstIndex(of: "=") else { continue }
                let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if let key = normalizeGitRemoteKey(value) {
                    keys.insert(key)
                }
            }
        }
        return keys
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
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            throw BinderError.invalidOperation("Only regular files can be attached. Folders are estimate-only.")
        }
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

        let contentTokens = estimator.estimateFile(sourceFileURL)
        let body = "Attached file: \(sourceFileURL.lastPathComponent)\n"
        let clip = Clip(
            id: clipID,
            captured: captured,
            sourceApp: "Finder",
            sourceTitle: sourceFileURL.lastPathComponent,
            sourceURL: nil,
            kind: .file,
            file: storedFileRef,
            tokens: contentTokens ?? 0,
            tokensExact: false,
            fileContentCounted: contentTokens != nil,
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
        if clip.kind == .file { clip.fileContentCounted = true }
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
        return clips.sorted {
            if $0.captured != $1.captured { return $0.captured > $1.captured }
            return $0.id > $1.id
        }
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
            estimatedTokens: estimator.estimate(content),
            purpose: def.normalizedPurpose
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
        edits: [SectionEdit]? = nil,
        prependAfterTitle: String? = nil,
        append: String? = nil,
        insertUnderHeading: HeadingInsertion? = nil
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
        } else if let prependAfterTitle {
            updated = SectionOperations.prependAfterTitle(prependAfterTitle, to: current.content)
        } else if let append {
            updated = SectionOperations.appendMarkdown(append, to: current.content)
        } else if let insertUnderHeading {
            updated = try SectionOperations.insertUnderHeading(insertUnderHeading, in: current.content, sectionSlug: sectionSlug)
        } else {
            throw BinderError.invalidOperation("update_section requires one of 'content', 'edits', 'prepend_after_title', 'append', or 'insert_under_heading'")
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
        purpose: String? = nil,
        after afterSlug: String? = nil
    ) throws -> (definition: SectionDefinition, touchedPaths: [String]) {
        var config = try loadProjectConfig(slug: slug)
        let sectionSlug = customSlug.map(BinderUtilities.slugify) ?? BinderUtilities.slugify(title)
        if config.sections.contains(where: { $0.slug == sectionSlug }) {
            throw BinderError.sectionAlreadyExists(project: slug, section: sectionSlug)
        }

        let def = SectionDefinition(slug: sectionSlug, title: title, style: style, purpose: purpose)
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
        let unknown = order.filter { bySlug[$0] == nil }
        guard unknown.isEmpty else {
            let available = config.sections.map(\.slug).joined(separator: ", ")
            throw BinderError.invalidOperation("Unknown section(s) in reorder_sections: \(unknown.joined(separator: ", ")). Available: \(available)")
        }
        var seen = Set<String>()
        var reordered: [SectionDefinition] = []
        for s in order where seen.insert(s).inserted {
            if let def = bySlug[s] {
                reordered.append(def)
            }
        }
        // Append any existing sections omitted from `order` so nothing is silently lost.
        for def in config.sections where !seen.contains(def.slug) {
            reordered.append(def)
        }
        config.sections = reordered
        return try saveProjectConfig(config, slug: slug)
    }

    public func renameSection(
        project slug: String,
        section sectionSlug: String,
        newTitle: String,
        newPurpose: String? = nil,
        updatePurpose: Bool = false
    ) throws -> String {
        var config = try loadProjectConfig(slug: slug)
        guard let idx = config.sections.firstIndex(where: { $0.slug == sectionSlug }) else {
            throw BinderError.sectionNotFound(project: slug, section: sectionSlug)
        }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BinderError.invalidOperation("Section title cannot be empty")
        }
        config.sections[idx].title = trimmed
        if updatePurpose {
            let cleanPurpose = newPurpose?.trimmingCharacters(in: .whitespacesAndNewlines)
            config.sections[idx].purpose = (cleanPurpose?.isEmpty ?? true) ? nil : cleanPurpose
        }
        return try saveProjectConfig(config, slug: slug)
    }

    public func deleteSection(project slug: String, section sectionSlug: String, baseVersion: String) throws -> [String] {
        var config = try loadProjectConfig(slug: slug)
        let current = try readSection(project: slug, section: sectionSlug)
        guard current.baseVersion == baseVersion else {
            throw BinderError.staleVersion(section: sectionSlug, expected: baseVersion, actual: current.baseVersion)
        }
        config.sections.removeAll { $0.slug == sectionSlug }
        config.contextPack.include.removeAll { ContextPackInclude.parse($0).slug == sectionSlug }
        for presetName in Array(config.contextPresets.keys) {
            config.contextPresets[presetName]?.include.removeAll {
                ContextPackInclude.parse($0).slug == sectionSlug
            }
        }
        let configPath = try saveProjectConfig(config, slug: slug)
        let fileURL = sectionFileURL(project: slug, section: sectionSlug)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        return [configPath, "\(slug)/sections/\(sectionSlug).md"]
    }

    /// Resolves a Binder-managed copy strictly inside `<project>/files/`.
    /// Returns `nil` for external linked paths (e.g., files > 50 MB) or any path outside `files/`
    /// so Binder never deletes original files outside its own managed storage.
    public func managedFileURL(project slug: String, fileRef: String?) -> URL? {
        guard let fileRef, !fileRef.isEmpty,
              !fileRef.hasPrefix("/"),
              fileRef.hasPrefix("files/") else {
            return nil
        }
        let filesDir = filesURL(for: slug).standardizedFileURL
        let candidate = projectURL(for: slug).appendingPathComponent(fileRef).standardizedFileURL
        guard candidate.path.hasPrefix(filesDir.path + "/") else {
            return nil
        }
        return candidate
    }

    public func deleteClip(
        project slug: String,
        clipID: String,
        removeManagedFile: Bool = true,
        stripSectionLinks: Bool = true
    ) throws -> [String] {
        let (url, inArchive) = try findClipURL(project: slug, clipID: clipID, includeArchive: true)
        let parsedClip = (try? String(contentsOf: url, encoding: .utf8)).flatMap { try? Clip.parse(from: $0) }
        try FileManager.default.removeItem(at: url)

        let folder = inArchive ? "archive" : "inbox"
        var touched = ["\(slug)/\(folder)/\(url.lastPathComponent)"]

        if let clip = parsedClip, clip.kind == .file {
            if removeManagedFile, let managedURL = managedFileURL(project: slug, fileRef: clip.file),
               FileManager.default.fileExists(atPath: managedURL.path) {
                try FileManager.default.removeItem(at: managedURL)
                touched.append("\(slug)/files/\(managedURL.lastPathComponent)")
            }
            if stripSectionLinks {
                touched.append(contentsOf: try stripFileReferencesFromSections(project: slug, clipID: clip.id, fileRef: clip.file))
            }
        }
        return touched
    }

    /// Removes a Binder-managed file copy in `<project>/files/` along with its clip record (if any)
    /// and section links. Never touches files outside `<project>/files/`.
    public func removeProjectFile(project slug: String, fileURL: URL) throws -> [String] {
        try BinderUtilities.validateIdentifier(slug, kind: "project")
        let filesDir = filesURL(for: slug).standardizedFileURL
        let resolved = fileURL.standardizedFileURL
        guard resolved.path.hasPrefix(filesDir.path + "/") else {
            throw BinderError.invalidOperation("Refusing to remove file outside Binder's managed files/ folder.")
        }
        let filename = resolved.lastPathComponent
        let fileRef = "files/\(filename)"
        var touched: [String] = []

        let matchingClips = ((try? listInbox(project: slug)) ?? []) + ((try? listArchive(project: slug)) ?? [])
        for clip in matchingClips where clip.file == fileRef {
            touched.append(contentsOf: try deleteClip(project: slug, clipID: clip.id, removeManagedFile: true, stripSectionLinks: true))
        }

        if FileManager.default.fileExists(atPath: resolved.path) {
            try FileManager.default.removeItem(at: resolved)
            touched.append("\(slug)/\(fileRef)")
        }
        touched.append(contentsOf: try stripFileReferencesFromSections(project: slug, clipID: nil, fileRef: fileRef))

        var seen = Set<String>()
        return touched.filter { seen.insert($0).inserted }
    }

    /// Moves an archived clip back into `inbox/`.
    public func restoreClipToInbox(project slug: String, clipID: String) throws -> [String] {
        let (url, inArchive) = try findClipURL(project: slug, clipID: clipID, includeArchive: true)
        guard inArchive else { return [] }
        let fm = FileManager.default
        try fm.createDirectory(at: inboxURL(for: slug), withIntermediateDirectories: true)
        let dest = inboxURL(for: slug).appendingPathComponent(url.lastPathComponent)
        try fm.moveItem(at: url, to: dest)
        return [
            "\(slug)/archive/\(url.lastPathComponent)",
            "\(slug)/inbox/\(url.lastPathComponent)"
        ]
    }

    private func stripFileReferencesFromSections(project slug: String, clipID: String?, fileRef: String?) throws -> [String] {
        guard clipID != nil || fileRef != nil else { return [] }
        let config = try loadProjectConfig(slug: slug)
        var touched: [String] = []
        for def in config.sections {
            let section = try readSectionFile(project: slug, definition: def)
            let updated = SectionOperations.removeFileReference(clipID: clipID, fileRef: fileRef, from: section.content)
            if updated != section.content {
                let secURL = sectionFileURL(project: slug, section: def.slug)
                try BinderUtilities.writeAtomically(Data(updated.utf8), to: secURL)
                touched.append("\(slug)/sections/\(def.slug).md")
            }
        }
        return touched
    }

    // MARK: - Context Pack

    public func buildContextPack(
        project slug: String,
        preset: String? = nil,
        budgetOverride: Int? = nil,
        includeOverride: [String]? = nil,
        includeAll: Bool = false,
        dueLookaheadDays: Int = ContextPackBuilder.defaultDueLookaheadDays,
        timeZone: TimeZone = .current,
        builtAt: Date = Date()
    ) throws -> ContextPack {
        var config = try loadProjectConfig(slug: slug)
        if let preset {
            guard let recipe = config.contextPresets[preset] else {
                throw BinderError.invalidOperation("Unknown context preset '\(preset)'. See list_projects for available names.")
            }
            config.contextPack = recipe
        }
        let sections = try readAllSections(project: slug, config: config)
        if let includeOverride {
            let validSlugs = Set(config.sections.map(\.slug))
            let parsed = includeOverride.map(ContextPackInclude.parse)
            let unknown = parsed
                .filter { !$0.isWildcard && !validSlugs.contains($0.slug) }
                .map(\.slug)
            if !unknown.isEmpty {
                let available = config.sections.map(\.slug).joined(separator: ", ")
                throw BinderError.invalidOperation("Unknown section(s) in include: \(unknown.joined(separator: ", ")). Available: \(available)")
            }
            for spec in parsed {
                if let heading = spec.heading, let sec = sections[spec.slug] {
                    _ = try SectionOperations.extractHeadingSubtree(
                        from: sec.content,
                        heading: heading,
                        sectionSlug: spec.slug
                    )
                }
            }
        }
        let builder = ContextPackBuilder(estimator: estimator)
        return builder.build(
            projectSlug: slug,
            config: config,
            sections: sections,
            budgetOverride: budgetOverride,
            includeOverride: includeOverride,
            includeAll: includeAll,
            dueLookaheadDays: dueLookaheadDays,
            timeZone: timeZone,
            builtAt: builtAt
        )
    }
}
