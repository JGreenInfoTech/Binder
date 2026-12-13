import Foundation

public struct SectionEdit: Codable, Sendable, Equatable {
    public var find: String
    public var replace: String

    public init(find: String, replace: String) {
        self.find = find
        self.replace = replace
    }
}

public struct SectionContent: Sendable, Equatable, Identifiable {
    public var id: String { slug }
    public var slug: String
    public var title: String
    public var style: SectionStyle
    public var content: String
    public var baseVersion: String
    public var estimatedTokens: Int

    public init(
        slug: String,
        title: String,
        style: SectionStyle,
        content: String,
        estimatedTokens: Int
    ) {
        self.slug = slug
        self.title = title
        self.style = style
        self.content = content
        self.baseVersion = BinderUtilities.versionHash(for: content)
        self.estimatedTokens = estimatedTokens
    }
}

public struct LogEntry: Sendable, Equatable {
    public var dateString: String
    public var heading: String
    public var fullText: String

    public init(dateString: String, heading: String, fullText: String) {
        self.dateString = dateString
        self.heading = heading
        self.fullText = fullText
    }
}

public enum SectionOperations {
    /// Applies search-and-replace hunks sequentially to section content.
    public static func applyEdits(_ edits: [SectionEdit], to content: String, sectionSlug: String) throws -> String {
        var result = content
        for edit in edits {
            guard let range = result.range(of: edit.find) else {
                throw BinderError.editTargetNotFound(section: sectionSlug, target: edit.find)
            }
            result.replaceSubrange(range, with: edit.replace)
        }
        return result
    }

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic"]

    /// Appends a clip's text (or markdown image/link for file clips) to a section
    /// with an invisible provenance marker `<!-- clip:<id> -->`.
    public static func appendClip(_ clip: Clip, to sectionContent: String) -> String {
        var block = "<!-- clip:\(clip.id) -->\n"
        if let note = clip.note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            block += "> \(note)\n\n"
        }

        if clip.kind == .file, let fileRef = clip.file, !fileRef.isEmpty {
            let url = URL(fileURLWithPath: fileRef)
            let name = clip.sourceTitle ?? url.lastPathComponent
            let relPath = fileRef.hasPrefix("/") ? fileRef : "../\(fileRef)"
            if imageExtensions.contains(url.pathExtension.lowercased()) {
                block += "![\(name)](\(relPath))"
            } else {
                block += "[\(name)](\(relPath))"
            }
        } else {
            block += clip.body.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let trimmedExisting = sectionContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedExisting.isEmpty {
            return block + "\n"
        }
        return trimmedExisting + "\n\n" + block + "\n"
    }

    /// Parses log-style entries headed by `## YYYY-MM-DD — <title>` (supports em-dash, en-dash, or hyphen).
    /// Returns any preamble before the first entry and the entries in document order.
    public static func parseLogEntries(from markdown: String) -> (preamble: String, entries: [LogEntry]) {
        let lines = markdown.components(separatedBy: "\n")
        var preambleLines: [String] = []
        var entries: [LogEntry] = []

        var currentDate: String?
        var currentHeading: String?
        var currentLines: [String] = []

        func flushCurrent() {
            if let date = currentDate, let heading = currentHeading {
                let text = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                entries.append(LogEntry(dateString: date, heading: heading, fullText: text))
            }
        }

        for line in lines {
            if let date = extractLogHeadingDate(from: line) {
                flushCurrent()
                currentDate = date
                currentHeading = line
                currentLines = [line]
            } else if currentDate != nil {
                currentLines.append(line)
            } else {
                preambleLines.append(line)
            }
        }
        flushCurrent()

        let preamble = preambleLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (preamble, entries)
    }

    /// Returns the newest `limit` log entries sorted newest-first by `YYYY-MM-DD`.
    public static func newestLogMarkdown(from markdown: String, limit: Int?) -> String {
        let (preamble, entries) = parseLogEntries(from: markdown)
        guard !entries.isEmpty else {
            return markdown
        }
        // Stable sort descending by ISO date string (YYYY-MM-DD sorts lexicographically).
        let sorted = entries.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.dateString != rhs.element.dateString {
                    return lhs.element.dateString > rhs.element.dateString
                }
                return lhs.offset > rhs.offset
            }
            .map(\.element)

        let sliced = limit.map { Array(sorted.prefix($0)) } ?? sorted
        var parts: [String] = []
        if !preamble.isEmpty {
            parts.append(preamble)
        }
        parts.append(contentsOf: sliced.map(\.fullText))
        return parts.joined(separator: "\n\n") + "\n"
    }

    private static func extractLogHeadingDate(from line: String) -> String? {
        guard line.hasPrefix("## ") else { return nil }
        let rest = String(line.dropFirst(3))
        guard rest.count >= 10 else { return nil }
        let dateCandidate = String(rest.prefix(10))
        // Validate YYYY-MM-DD
        let chars = Array(dateCandidate)
        guard chars[4] == "-", chars[7] == "-" else { return nil }
        let digitIndices = [0, 1, 2, 3, 5, 6, 8, 9]
        guard digitIndices.allSatisfy({ chars[$0].isASCII && chars[$0].isNumber }) else {
            return nil
        }
        return dateCandidate
    }
}
