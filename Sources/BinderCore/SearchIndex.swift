import Foundation
import SQLite3

public struct SearchHit: Codable, Sendable, Equatable {
    public var project: String
    public var kind: String // "section" | "inbox" | "archive"
    public var id: String   // section slug or clip ID
    public var title: String
    public var snippet: String

    public init(project: String, kind: String, id: String, title: String, snippet: String) {
        self.project = project
        self.kind = kind
        self.id = id
        self.title = title
        self.snippet = snippet
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Rebuildable SQLite FTS5 search index in `.binder/index.sqlite` (WAL mode).
/// `Binder.app` writes/rebuilds it; `binder-mcp` opens it read-only and falls back to direct file scan if absent.
public final class SQLiteSearchIndex {
    public let dbURL: URL

    public init(dbURL: URL) {
        self.dbURL = dbURL
    }

    public func rebuild(from store: BinderStore) throws {
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let db else {
            throw BinderError.ioFailed("Could not open index.sqlite for writing")
        }
        defer { sqlite3_close(db) }

        try exec(db, "PRAGMA journal_mode=WAL;")
        try exec(db, "PRAGMA synchronous=NORMAL;")
        try exec(db, "DROP TABLE IF EXISTS documents;")
        try exec(db, """
            CREATE VIRTUAL TABLE documents USING fts5(
                project UNINDEXED,
                kind UNINDEXED,
                doc_id UNINDEXED,
                title,
                body,
                tokenize='unicode61'
            );
            """)

        try exec(db, "BEGIN TRANSACTION;")
        var insertStmt: OpaquePointer?
        let sql = "INSERT INTO documents(project, kind, doc_id, title, body) VALUES (?, ?, ?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &insertStmt, nil) == SQLITE_OK, let stmt = insertStmt else {
            _ = try? exec(db, "ROLLBACK;")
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
            let sections = try store.readAllSections(project: slug)
            for (_, section) in sections {
                insert(project: slug, kind: "section", id: section.slug, title: section.title, body: section.content)
            }
            for clip in try store.listInbox(project: slug) {
                let title = clip.sourceTitle ?? clip.sourceApp ?? clip.id
                let body = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                insert(project: slug, kind: "inbox", id: clip.id, title: title, body: body)
            }
            for clip in try store.listArchive(project: slug) {
                let title = clip.sourceTitle ?? clip.sourceApp ?? clip.id
                let body = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                insert(project: slug, kind: "archive", id: clip.id, title: title, body: body)
            }
        }

        try exec(db, "COMMIT;")
    }

    /// Queries `.binder/index.sqlite` in read-only mode. Returns `nil` if the database doesn't exist or cannot be queried.
    public func searchReadOnly(query: String, project: String? = nil, limit: Int = 20) -> [SearchHit]? {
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

        let sql: String
        if project != nil {
            sql = """
                SELECT project, kind, doc_id, title, snippet(documents, 4, '[', ']', '…', 18)
                FROM documents
                WHERE documents MATCH ? AND project = ?
                ORDER BY bm25(documents)
                LIMIT ?;
                """
        } else {
            sql = """
                SELECT project, kind, doc_id, title, snippet(documents, 4, '[', ']', '…', 18)
                FROM documents
                WHERE documents MATCH ?
                ORDER BY bm25(documents)
                LIMIT ?;
                """
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, sanitized, -1, sqliteTransient)
        if let project {
            sqlite3_bind_text(stmt, 2, project, -1, sqliteTransient)
            sqlite3_bind_int(stmt, 3, Int32(max(1, limit)))
        } else {
            sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
        }

        var hits: [SearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let p = columnString(stmt, 0)
            let k = columnString(stmt, 1)
            let id = columnString(stmt, 2)
            let title = columnString(stmt, 3)
            let snippet = columnString(stmt, 4)
            hits.append(SearchHit(project: p, kind: k, id: id, title: title, snippet: snippet))
        }
        return hits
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
    public func search(query: String, project: String? = nil, limit: Int = 20) throws -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let index = SQLiteSearchIndex(dbURL: indexSQLiteURL)
        if let ftsHits = index.searchReadOnly(query: trimmed, project: project, limit: limit) {
            return ftsHits
        }

        // Direct filesystem fallback (works even when Binder.app has never built index.sqlite).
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
            for (_, section) in sections.sorted(by: { $0.key < $1.key }) {
                if let snippet = makeSnippet(in: section.content, needle: needle) ?? makeSnippet(in: section.title, needle: needle) {
                    hits.append(SearchHit(project: slug, kind: "section", id: section.slug, title: section.title, snippet: snippet))
                }
            }
            for clip in try listInbox(project: slug) {
                let haystack = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                if let snippet = makeSnippet(in: haystack, needle: needle) {
                    hits.append(SearchHit(project: slug, kind: "inbox", id: clip.id, title: clip.sourceTitle ?? clip.id, snippet: snippet))
                }
            }
            for clip in try listArchive(project: slug) {
                let haystack = [clip.note, clip.body].compactMap { $0 }.joined(separator: "\n")
                if let snippet = makeSnippet(in: haystack, needle: needle) {
                    hits.append(SearchHit(project: slug, kind: "archive", id: clip.id, title: clip.sourceTitle ?? clip.id, snippet: snippet))
                }
            }
        }

        return Array(hits.prefix(max(1, limit)))
    }

    private func makeSnippet(in text: String, needle: String) -> String? {
        let lower = text.lowercased()
        guard let range = lower.range(of: needle) else { return nil }
        let start = lower.index(range.lowerBound, offsetBy: -60, limitedBy: lower.startIndex) ?? lower.startIndex
        let end = lower.index(range.upperBound, offsetBy: 100, limitedBy: lower.endIndex) ?? lower.endIndex
        let rawSlice = String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
        let prefix = start > lower.startIndex ? "…" : ""
        let suffix = end < lower.endIndex ? "…" : ""
        return "\(prefix)\(rawSlice)\(suffix)"
    }
}
