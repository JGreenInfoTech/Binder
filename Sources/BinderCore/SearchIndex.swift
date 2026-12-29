import Foundation
import SQLite3

public struct SearchHit: Codable, Sendable, Equatable {
    public var project: String
    public var kind: String // "section" | "inbox" | "archive"
    public var id: String   // section slug or clip ID
    public var title: String
    public var heading: String?
    public var snippet: String

    public init(
        project: String,
        kind: String,
        id: String,
        title: String,
        snippet: String,
        heading: String? = nil
    ) {
        self.project = project
        self.kind = kind
        self.id = id
        self.title = title
        self.heading = heading
        self.snippet = snippet
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Rebuildable SQLite FTS5 search index and token-count cache in `.binder/index.sqlite` (WAL mode).
/// `Binder.app` writes/updates it incrementally; `binder-mcp` opens it read-only and falls back to direct file scan if absent.
public final class SQLiteSearchIndex: Sendable {
    public let dbURL: URL

    public init(dbURL: URL) {
        self.dbURL = dbURL
    }

    private func openWritable() throws -> OpaquePointer {
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let db else {
            throw BinderError.ioFailed("Could not open index.sqlite for writing")
        }
        sqlite3_busy_timeout(db, 1000)
        try exec(db, "PRAGMA journal_mode=WAL;")
        try exec(db, "PRAGMA synchronous=NORMAL;")
        try ensureSchema(db)
        return db
    }

    private func ensureSchema(_ db: OpaquePointer) throws {
        try exec(db, """
            CREATE VIRTUAL TABLE IF NOT EXISTS documents USING fts5(
                project UNINDEXED,
                kind UNINDEXED,
                doc_id UNINDEXED,
                title,
                body,
                tokenize='unicode61'
            );
            """)
        try exec(db, """
            CREATE TABLE IF NOT EXISTS token_cache (
                content_hash TEXT NOT NULL,
                model TEXT NOT NULL,
                tokens INTEGER NOT NULL,
                PRIMARY KEY (content_hash, model)
            );
            """)
    }

    /// Rebuilds the full FTS5 documents table while preserving cached token counts.
    public func rebuild(from store: BinderStore) throws {
        let db = try openWritable()
        defer { sqlite3_close(db) }

        try exec(db, "BEGIN TRANSACTION;")
        do {
            try exec(db, "DELETE FROM documents;")
            var insertStmt: OpaquePointer?
            let sql = "INSERT INTO documents(project, kind, doc_id, title, body) VALUES (?, ?, ?, ?, ?);"
            guard sqlite3_prepare_v2(db, sql, -1, &insertStmt, nil) == SQLITE_OK, let stmt = insertStmt else {
                throw BinderError.ioFailed("Failed to prepare FTS5 insert")
            }
            defer { sqlite3_finalize(stmt) }

            func insert(project: String, kind: String, id: String, title: String, body: String) {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, project, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 2, kind, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 3, id, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 4, title, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 5, body, -1, sqliteTransient)
                sqlite3_step(stmt)
            }

            for slug in try store.listProjectSlugs() {
                guard let sections = try? store.readAllSections(project: slug) else { continue }
                let filedClipIDs = Self.extractFiledClipIDs(from: sections)
                for (_, section) in sections {
                    insert(project: slug, kind: "section", id: section.slug, title: section.title, body: section.content)
                }
                for clip in (try? store.listInbox(project: slug)) ?? [] {
                    let title = clip.sourceTitle ?? clip.sourceURL ?? clip.sourceApp ?? clip.id
                    let body = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                    insert(project: slug, kind: "inbox", id: clip.id, title: title, body: body)
                }
                for clip in (try? store.listArchive(project: slug)) ?? [] {
                    // Avoid duplicate archive hits when a text clip is already embedded verbatim in a section.
                    if clip.kind == .text && filedClipIDs.contains(clip.id) { continue }
                    let title = clip.sourceTitle ?? clip.sourceURL ?? clip.sourceApp ?? clip.id
                    let body = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                    insert(project: slug, kind: "archive", id: clip.id, title: title, body: body)
                }
            }
            try exec(db, "COMMIT;")
        } catch {
            _ = try? exec(db, "ROLLBACK;")
            throw error
        }
    }

    /// Incrementally updates a single project's entries in FTS5 (fast, avoids reindexing unrelated projects).
    public func reindexProject(_ slug: String, from store: BinderStore) throws {
        let db = try openWritable()
        defer { sqlite3_close(db) }

        try exec(db, "BEGIN TRANSACTION;")
        do {
            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM documents WHERE project = ?;", -1, &delStmt, nil) == SQLITE_OK, let delStmt {
                sqlite3_bind_text(delStmt, 1, slug, -1, sqliteTransient)
                sqlite3_step(delStmt)
                sqlite3_finalize(delStmt)
            }

            var insertStmt: OpaquePointer?
            let sql = "INSERT INTO documents(project, kind, doc_id, title, body) VALUES (?, ?, ?, ?, ?);"
            guard sqlite3_prepare_v2(db, sql, -1, &insertStmt, nil) == SQLITE_OK, let stmt = insertStmt else {
                throw BinderError.ioFailed("Failed to prepare FTS5 insert")
            }
            defer { sqlite3_finalize(stmt) }

            func insert(kind: String, id: String, title: String, body: String) {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, slug, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 2, kind, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 3, id, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 4, title, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 5, body, -1, sqliteTransient)
                sqlite3_step(stmt)
            }

            let sections = (try? store.readAllSections(project: slug)) ?? [:]
            let filedClipIDs = Self.extractFiledClipIDs(from: sections)
            for (_, section) in sections {
                insert(kind: "section", id: section.slug, title: section.title, body: section.content)
            }
            for clip in (try? store.listInbox(project: slug)) ?? [] {
                let title = clip.sourceTitle ?? clip.sourceURL ?? clip.sourceApp ?? clip.id
                let body = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                insert(kind: "inbox", id: clip.id, title: title, body: body)
            }
            for clip in (try? store.listArchive(project: slug)) ?? [] {
                if clip.kind == .text && filedClipIDs.contains(clip.id) { continue }
                let title = clip.sourceTitle ?? clip.sourceURL ?? clip.sourceApp ?? clip.id
                let body = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                insert(kind: "archive", id: clip.id, title: title, body: body)
            }

            try exec(db, "COMMIT;")
        } catch {
            _ = try? exec(db, "ROLLBACK;")
            throw error
        }
    }

    // MARK: - Token Count Cache

    public func cachedTokenCount(contentHash: String, model: String) -> Int? {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        var stmt: OpaquePointer?
        let sql = "SELECT tokens FROM token_cache WHERE content_hash = ? AND model = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, contentHash, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, model, -1, sqliteTransient)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int64(stmt, 0))
        }
        return nil
    }

    public func storeTokenCount(contentHash: String, model: String, tokens: Int) throws {
        let db = try openWritable()
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO token_cache(content_hash, model, tokens) VALUES (?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw BinderError.ioFailed("Failed to prepare token_cache upsert")
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, contentHash, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, model, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 3, Int64(tokens))
        sqlite3_step(stmt)
    }

    // MARK: - Search

    /// Queries `.binder/index.sqlite` in read-only mode. Returns `nil` if the database doesn't exist or cannot be queried.
    public func searchReadOnly(query: String, project: String? = nil, limit: Int = 20, includeArchive: Bool = true) -> [SearchHit]? {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        let sanitized = sanitizeFTSQuery(query)
        guard !sanitized.isEmpty else { return [] }

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db else {
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        var clauses = ["documents MATCH ?"]
        if project != nil { clauses.append("project = ?") }
        if !includeArchive { clauses.append("kind != 'archive'") }
        let sql = """
            SELECT project, kind, doc_id, title, snippet(documents, 4, '[', ']', '…', 18)
            FROM documents
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY bm25(documents)
            LIMIT ?;
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var bindIndex: Int32 = 1
        sqlite3_bind_text(stmt, bindIndex, sanitized, -1, sqliteTransient)
        bindIndex += 1
        if let project {
            sqlite3_bind_text(stmt, bindIndex, project, -1, sqliteTransient)
            bindIndex += 1
        }
        sqlite3_bind_int(stmt, bindIndex, Int32(max(1, limit)))

        var hits: [SearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            hits.append(SearchHit(
                project: columnString(stmt, 0),
                kind: columnString(stmt, 1),
                id: columnString(stmt, 2),
                title: columnString(stmt, 3),
                snippet: columnString(stmt, 4)
            ))
        }
        return hits
    }

    static func extractFiledClipIDs(from sections: [String: SectionContent]) -> Set<String> {
        var ids = Set<String>()
        let prefix = "<!-- clip:"
        let suffix = " -->"
        for section in sections.values {
            var searchStart = section.content.startIndex
            while let start = section.content.range(of: prefix, range: searchStart..<section.content.endIndex) {
                let idStart = start.upperBound
                guard let end = section.content.range(of: suffix, range: idStart..<section.content.endIndex) else {
                    break
                }
                let id = String(section.content[idStart..<end.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !id.isEmpty {
                    ids.insert(id)
                }
                searchStart = end.upperBound
            }
        }
        return ids
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown sqlite error"
            sqlite3_free(errMsg)
            throw BinderError.ioFailed("SQLite error: \(msg)")
        }
    }

    private func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }

    private func sanitizeFTSQuery(_ raw: String) -> String {
        let terms = raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return terms.map { "\"\($0)\"*" }.joined(separator: " ")
    }
}

extension BinderStore {
    /// Full-text search across sections and clips. Uses read-only SQLite FTS5 when `index.sqlite` exists,
    /// falling back transparently to direct file scanning when the index is absent.
    public func search(query: String, project: String? = nil, limit: Int = 20, includeArchive: Bool = true) throws -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let project {
            try BinderUtilities.validateIdentifier(project, kind: "project")
        }

        let index = SQLiteSearchIndex(dbURL: indexSQLiteURL)
        if var ftsHits = index.searchReadOnly(query: trimmed, project: project, limit: limit, includeArchive: includeArchive) {
            var sectionCache: [String: SectionContent] = [:]
            for idx in ftsHits.indices where ftsHits[idx].kind == "section" {
                let key = "\(ftsHits[idx].project)::\(ftsHits[idx].id)"
                if sectionCache[key] == nil {
                    sectionCache[key] = try? readSection(project: ftsHits[idx].project, section: ftsHits[idx].id)
                }
                if let sec = sectionCache[key] {
                    ftsHits[idx].heading = SectionOperations.findEnclosingHeading(
                        in: sec.content,
                        query: trimmed,
                        snippet: ftsHits[idx].snippet
                    )
                }
            }
            return ftsHits
        }

        let targetSlugs: [String]
        if let project {
            targetSlugs = [project]
        } else {
            targetSlugs = try listProjectSlugs()
        }

        let needle = trimmed.lowercased()
        var hits: [SearchHit] = []

        for slug in targetSlugs {
            let sections = try readAllSections(project: slug)
            let filedClipIDs = SQLiteSearchIndex.extractFiledClipIDs(from: sections)
            for (_, section) in sections.sorted(by: { $0.key < $1.key }) {
                if let (snippet, matchIndex) = makeSnippetWithLocation(in: section.content, needle: needle) {
                    let enclosing = SectionOperations.enclosingHeading(in: section.content, forMatchAt: matchIndex)
                    hits.append(SearchHit(
                        project: slug,
                        kind: "section",
                        id: section.slug,
                        title: section.title,
                        snippet: snippet,
                        heading: enclosing
                    ))
                } else if let (snippet, _) = makeSnippetWithLocation(in: section.title, needle: needle) {
                    hits.append(SearchHit(project: slug, kind: "section", id: section.slug, title: section.title, snippet: snippet))
                }
            }
            for clip in try listInbox(project: slug) {
                let haystack = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                if let (snippet, _) = makeSnippetWithLocation(in: haystack, needle: needle) {
                    hits.append(SearchHit(project: slug, kind: "inbox", id: clip.id, title: clip.sourceTitle ?? clip.sourceURL ?? clip.id, snippet: snippet))
                }
            }
            if includeArchive {
                for clip in try listArchive(project: slug) {
                    if clip.kind == .text && filedClipIDs.contains(clip.id) { continue }
                    let haystack = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                    if let (snippet, _) = makeSnippetWithLocation(in: haystack, needle: needle) {
                        hits.append(SearchHit(project: slug, kind: "archive", id: clip.id, title: clip.sourceTitle ?? clip.sourceURL ?? clip.id, snippet: snippet))
                    }
                }
            }
        }

        return Array(hits.prefix(max(1, limit)))
    }

    private func makeSnippetWithLocation(in text: String, needle: String) -> (snippet: String, matchStart: String.Index)? {
        guard let range = text.range(of: needle, options: .caseInsensitive) else { return nil }
        let start = text.index(range.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 100, limitedBy: text.endIndex) ?? text.endIndex
        let rawSlice = String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        return ("\(prefix)\(rawSlice)\(suffix)", range.lowerBound)
    }
}
