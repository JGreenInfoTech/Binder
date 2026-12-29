import Foundation

public struct SectionEdit: Codable, Sendable, Equatable {
    public var find: String
    public var replace: String
    public var replaceAll: Bool?

    private enum CodingKeys: String, CodingKey {
        case find
        case replace
        case replaceAll = "replace_all"
    }

    public init(find: String, replace: String, replaceAll: Bool? = nil) {
        self.find = find
        self.replace = replace
        self.replaceAll = replaceAll
    }
}

public struct HeadingInsertion: Codable, Sendable, Equatable {
    public var heading: String
    public var position: String?
    public var text: String

    public init(heading: String, position: String? = nil, text: String) {
        self.heading = heading
        self.position = position
        self.text = text
    }
}

public struct MarkdownHeading: Sendable, Equatable {
    public var level: Int
    public var rawLine: String
    public var title: String
    public var lineIndex: Int
    public var endLineIndex: Int

    public init(level: Int, rawLine: String, title: String, lineIndex: Int, endLineIndex: Int) {
        self.level = level
        self.rawLine = rawLine
        self.title = title
        self.lineIndex = lineIndex
        self.endLineIndex = endLineIndex
    }
}

public struct SectionContent: Sendable, Equatable, Identifiable {
    public var id: String { slug }
    public var slug: String
    public var title: String
    public var style: SectionStyle
    public var purpose: String?
    public var content: String
    public var baseVersion: String
    public var estimatedTokens: Int

    public init(
        slug: String,
        title: String,
        style: SectionStyle,
        content: String,
        estimatedTokens: Int,
        purpose: String? = nil
    ) {
        self.slug = slug
        self.title = title
        self.style = style
        self.purpose = purpose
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

/// CommonMark-compliant fenced code block state machine supporting variable fence lengths (3, 4, 5+ backticks or tildes).
/// Ensures a 4-backtick ```` ````markdown ```` fence is never prematurely closed by an inner 3-backtick ```` ``` ```` example,
/// and single-line inline backtick spans like ```` ```code``` ```` are not mistaken for unclosed fences.
package struct MarkdownFenceTracker: Sendable {
    private var activeChar: Character?
    private var activeCount: Int = 0

    package init() {}

    /// Advances fence state for `rawLine` and returns `true` when the line is a fence delimiter or inside an open fenced block.
    package mutating func processLine(_ rawLine: String) -> Bool {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if let openChar = activeChar {
            if let first = trimmed.first, first == openChar {
                let runLen = trimmed.prefix(while: { $0 == openChar }).count
                let rest = trimmed.dropFirst(runLen).trimmingCharacters(in: .whitespaces)
                if runLen >= activeCount && rest.isEmpty {
                    activeChar = nil
                    activeCount = 0
                }
            }
            return true
        }

        if let first = trimmed.first, first == "`" || first == "~" {
            let runLen = trimmed.prefix(while: { $0 == first }).count
            if runLen >= 3 {
                let rest = trimmed.dropFirst(runLen)
                // Per CommonMark §4.5, backtick fence info strings cannot contain backtick characters.
                if first == "`" && rest.contains("`") {
                    return false
                }
                activeChar = first
                activeCount = runLen
                return true
            }
        }
        return false
    }
}

public enum SectionOperations {
    /// Applies search-and-replace hunks sequentially to section content.
    /// Rejects targets that match zero times, or more than once unless `edit.replaceAll == true`.
    public static func applyEdits(_ edits: [SectionEdit], to content: String, sectionSlug: String) throws -> String {
        var result = content
        for edit in edits {
            guard !edit.find.isEmpty else {
                throw BinderError.invalidOperation("Edit 'find' string cannot be empty in section '\(sectionSlug)'")
            }
            var matches: [Range<String.Index>] = []
            var searchStart = result.startIndex
            while let range = result.range(of: edit.find, range: searchStart..<result.endIndex) {
                matches.append(range)
                searchStart = range.upperBound
            }
            if matches.isEmpty {
                throw BinderError.editTargetNotFound(section: sectionSlug, target: edit.find)
            }
            if matches.count > 1 && edit.replaceAll != true {
                throw BinderError.editTargetAmbiguous(section: sectionSlug, target: edit.find, count: matches.count)
            }
            for range in matches.reversed() {
                result.replaceSubrange(range, with: edit.replace)
            }
        }
        return result
    }

    /// Checks whether every surgical `find` hunk matches uniquely on `content` over disjoint ranges
    /// and can be applied cleanly without overlap. Used for opt-in `allow_rebase` concurrency recovery.
    public static func canCleanlyRebaseEdits(_ edits: [SectionEdit], onto content: String) -> Bool {
        guard !edits.isEmpty else { return false }
        var matchedRanges: [Range<String.Index>] = []
        for edit in edits {
            guard edit.replaceAll != true, !edit.find.isEmpty else { return false }
            var found: [Range<String.Index>] = []
            var start = content.startIndex
            while let r = content.range(of: edit.find, range: start..<content.endIndex) {
                found.append(r)
                start = r.upperBound
            }
            guard found.count == 1 else { return false }
            let range = found[0]
            if matchedRanges.contains(where: { $0.overlaps(range) }) {
                return false
            }
            matchedRanges.append(range)
        }
        return (try? applyEdits(edits, to: content, sectionSlug: "_rebase")) != nil
    }

    /// Inserts `addition` immediately after a leading `# <Title>` line if present, or at the top of the section.
    public static func prependAfterTitle(_ addition: String, to content: String) -> String {
        let cleanAddition = trimVerticalNewlines(addition)
        guard !cleanAddition.isEmpty else { return content }

        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        let trimmedExisting = trimVerticalNewlines(normalized)
        guard !trimmedExisting.isEmpty else {
            return cleanAddition + "\n"
        }

        let lines = trimmedExisting.components(separatedBy: "\n")
        if let first = lines.first, first.trimmingCharacters(in: .whitespaces).hasPrefix("# ") {
            let rest = trimVerticalNewlines(lines.dropFirst().joined(separator: "\n"))
            if rest.isEmpty {
                return first + "\n\n" + cleanAddition + "\n"
            }
            let lastAddLine = cleanAddition.components(separatedBy: "\n").last ?? ""
            let firstRestLine = rest.components(separatedBy: "\n").first ?? ""
            let sep = (isListLine(lastAddLine) && isListLine(firstRestLine)) ? "\n" : "\n\n"
            return first + "\n\n" + cleanAddition + sep + rest + "\n"
        }
        let lastAddLine = cleanAddition.components(separatedBy: "\n").last ?? ""
        let firstExistingLine = lines.first ?? ""
        let sep = (isListLine(lastAddLine) && isListLine(firstExistingLine)) ? "\n" : "\n\n"
        return cleanAddition + sep + trimmedExisting + "\n"
    }

    /// Appends `addition` cleanly to the end of a section, keeping consecutive markdown list items tight
    /// and separating prose/heading blocks with a single blank line.
    public static func appendMarkdown(_ addition: String, to content: String) -> String {
        let cleanAddition = trimVerticalNewlines(addition)
        guard !cleanAddition.isEmpty else { return content }

        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        let trimmedExisting = trimVerticalNewlines(normalized)
        guard !trimmedExisting.isEmpty else {
            return cleanAddition + "\n"
        }

        let lastExistingLine = trimmedExisting.components(separatedBy: "\n").last ?? ""
        let firstNewLine = cleanAddition.components(separatedBy: "\n").first ?? ""
        let separator = (isListLine(lastExistingLine) && isListLine(firstNewLine)) ? "\n" : "\n\n"
        return trimmedExisting + separator + cleanAddition + "\n"
    }

    /// Inserts `insertion.text` at the `"top"` or `"bottom"` (default) of the target heading's subtree.
    public static func insertUnderHeading(_ insertion: HeadingInsertion, in content: String, sectionSlug: String) throws -> String {
        let pos = (insertion.position ?? "bottom").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard pos == "top" || pos == "bottom" else {
            throw BinderError.invalidOperation("insert_under_heading position must be 'top' or 'bottom', got '\(pos)'")
        }
        let cleanAddition = trimVerticalNewlines(insertion.text)
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        let headings = parseHeadings(in: normalized)
        let target = try matchHeading(insertion.heading, in: headings, sectionSlug: sectionSlug)
        guard !cleanAddition.isEmpty else { return content }

        let lines = normalized.components(separatedBy: "\n")
        let beforeAndHeading = Array(lines[0...target.lineIndex])
        let subtreeBodyLines = Array(lines[(target.lineIndex + 1)..<target.endLineIndex])
        let afterSubtreeLines = Array(lines[target.endLineIndex..<lines.count])

        let hadLeadingBlank = subtreeBodyLines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true
        let subtreeBody = trimVerticalNewlines(subtreeBodyLines.joined(separator: "\n"))
        let afterBody = trimVerticalNewlines(afterSubtreeLines.joined(separator: "\n"))

        let newSubtreeBody: String
        if subtreeBody.isEmpty {
            newSubtreeBody = cleanAddition
        } else if pos == "top" {
            let firstBodyLine = subtreeBody.components(separatedBy: "\n").first ?? ""
            let lastAddLine = cleanAddition.components(separatedBy: "\n").last ?? ""
            let sep = (isListLine(lastAddLine) && isListLine(firstBodyLine)) ? "\n" : "\n\n"
            newSubtreeBody = cleanAddition + sep + subtreeBody
        } else {
            let lastBodyLine = subtreeBody.components(separatedBy: "\n").last ?? ""
            let firstAddLine = cleanAddition.components(separatedBy: "\n").first ?? ""
            let sep = (isListLine(lastBodyLine) && isListLine(firstAddLine)) ? "\n" : "\n\n"
            newSubtreeBody = subtreeBody + sep + cleanAddition
        }

        let headingToBodySep = (subtreeBody.isEmpty || hadLeadingBlank) ? "\n\n" : "\n"
        var headLines = beforeAndHeading
        while headLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            headLines.removeLast()
        }
        var assembled = headLines.joined(separator: "\n") + headingToBodySep + newSubtreeBody
        if !afterBody.isEmpty {
            assembled += "\n\n" + afterBody
        }
        return assembled + "\n"
    }

    // MARK: - Heading Parsing, Sub-Section Extraction & Search Attribution

    /// Parses all fence-aware ATX Markdown headings (`#` through `######`) and their subtree line ranges.
    public static func parseHeadings(in markdown: String) -> [MarkdownHeading] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var rawHeadings: [(level: Int, rawLine: String, title: String, lineIndex: Int)] = []
        var fenceTracker = MarkdownFenceTracker()

        for (idx, line) in lines.enumerated() {
            if fenceTracker.processLine(line) { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let parsed = parseATXHeadingLine(trimmed) {
                rawHeadings.append((parsed.level, trimmed, parsed.title, idx))
            }
        }

        var result: [MarkdownHeading] = []
        for (i, h) in rawHeadings.enumerated() {
            var endIdx = lines.count
            for next in rawHeadings[(i + 1)...] {
                if next.level <= h.level {
                    endIdx = next.lineIndex
                    break
                }
            }
            result.append(MarkdownHeading(
                level: h.level,
                rawLine: h.rawLine,
                title: h.title,
                lineIndex: h.lineIndex,
                endLineIndex: endIdx
            ))
        }
        return result
    }

    /// Extracts a single ATX heading and its full nested subtree.
    public static func extractHeadingSubtree(
        from markdown: String,
        heading query: String,
        sectionSlug: String
    ) throws -> (heading: MarkdownHeading, content: String) {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let headings = parseHeadings(in: normalized)
        let matched = try matchHeading(query, in: headings, sectionSlug: sectionSlug)
        let lines = normalized.components(separatedBy: "\n")
        let slice = lines[matched.lineIndex..<matched.endLineIndex].joined(separator: "\n")
        let cleaned = trimVerticalNewlines(slice)
        return (matched, cleaned.isEmpty ? "" : cleaned + "\n")
    }

    /// Builds a Markdown heading outline (Table of Contents) with estimated token counts per heading subtree.
    public static func buildTableOfContents(from markdown: String, estimator: TokenEstimator) -> String {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let headings = parseHeadings(in: normalized)
        guard !headings.isEmpty else {
            return "_(No headings in section)_\n"
        }
        let lines = normalized.components(separatedBy: "\n")
        let minLevel = headings.map(\.level).min() ?? 1
        var out: [String] = []
        for h in headings {
            let subtree = lines[h.lineIndex..<h.endLineIndex].joined(separator: "\n")
            let tokens = estimator.estimate(subtree)
            let indent = String(repeating: "  ", count: max(0, h.level - minLevel))
            let hashes = String(repeating: "#", count: h.level)
            out.append("\(indent)- `\(hashes) \(h.title)` (~\(tokens) tokens)")
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// Finds the nearest enclosing sub-section heading (`##`..`######`) at a character index in `markdown`.
    public static func enclosingHeading(in markdown: String, forMatchAt matchIndex: String.Index) -> String? {
        let prefix = markdown[..<matchIndex]
        let matchLine = prefix.reduce(into: 0) { count, ch in
            if ch == "\n" { count += 1 }
        }
        let headings = parseHeadings(in: markdown)
        return headings
            .filter { $0.level >= 2 && $0.lineIndex <= matchLine && matchLine < $0.endLineIndex }
            .last?
            .rawLine
    }

    /// Resolves the nearest enclosing `##`..`######` heading for a search hit (works for both FTS5 snippets and multi-term queries).
    public static func findEnclosingHeading(in markdown: String, query: String, snippet: String?) -> String? {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let headings = parseHeadings(in: normalized).filter { $0.level >= 2 }
        guard !headings.isEmpty else { return nil }
        let lines = normalized.components(separatedBy: "\n")

        // 1. Collect all contiguous case-insensitive occurrences of `query`. If every exact match falls
        //    under the same deepest sub-section heading (e.g. an identifier like `HATZ_M365_READ_ONLY`
        //    whose underscore-split tokens also appear separately elsewhere), attribute unambiguously to it.
        var exactHeadings: [String] = []
        var searchStart = normalized.startIndex
        while !query.isEmpty,
              let r = normalized.range(of: query, options: .caseInsensitive, range: searchStart..<normalized.endIndex) {
            if let h = enclosingHeading(in: normalized, forMatchAt: r.lowerBound),
               !exactHeadings.contains(h) {
                exactHeadings.append(h)
            }
            searchStart = r.upperBound
        }
        if exactHeadings.count == 1 {
            return exactHeadings[0]
        }

        // 2. When `query` appears across multiple sub-sections (or is a non-contiguous multi-term FTS5 query),
        //    use exact line-mapped snippet attribution: removing `[` and `]` preserves every `\n` line index
        //    identically between `snippet` and `normalized`.
        if let snippet, !snippet.isEmpty {
            let trimmedSnippet = trimLeadingAndTrailingEllipsis(snippet)
            let cleanExcerpt = stripHighlightBrackets(trimmedSnippet)
            let cleanDoc = stripHighlightBrackets(normalized)
            if !cleanExcerpt.isEmpty,
               let excerptRange = cleanDoc.range(of: cleanExcerpt) {
                let startLine = cleanDoc[..<excerptRange.lowerBound].reduce(into: 0) { acc, ch in
                    if ch == "\n" { acc += 1 }
                }
                let snippetLines = trimmedSnippet.components(separatedBy: "\n")
                var scoreByHeadingIdx: [Int: Int] = [:]
                for (offset, sLine) in snippetLines.enumerated() {
                    let docLine = startLine + offset
                    let bracketHits = sLine.reduce(into: 0) { acc, ch in
                        if ch == "[" { acc += 1 }
                    }
                    let lineWeight = bracketHits > 0
                        ? bracketHits * 10
                        : (sLine.range(of: query, options: .caseInsensitive) != nil ? 5 : 0)
                    guard lineWeight > 0 else { continue }
                    if let hIdx = headings.indices.last(where: {
                        headings[$0].lineIndex <= docLine && docLine < headings[$0].endLineIndex
                    }) {
                        scoreByHeadingIdx[hIdx, default: 0] += lineWeight
                    }
                }
                if let bestIdx = scoreByHeadingIdx.keys.max(by: { lhs, rhs in
                    let lScore = scoreByHeadingIdx[lhs, default: 0]
                    let rScore = scoreByHeadingIdx[rhs, default: 0]
                    if lScore != rScore { return lScore < rScore }
                    if headings[lhs].level != headings[rhs].level { return headings[lhs].level < headings[rhs].level }
                    return lhs < rhs
                }) {
                    return headings[bestIdx].rawLine
                }
                let midLine = startLine + (snippetLines.count / 2)
                if let hIdx = headings.indices.last(where: {
                    headings[$0].lineIndex <= midLine && docLineIsWithin(midLine, heading: headings[$0])
                }) {
                    return headings[hIdx].rawLine
                }
            }
        }

        if let firstExact = exactHeadings.first {
            return firstExact
        }

        // 3. Score tokenized query terms across heading subtrees (tie-breaking toward deepest heading)
        let terms = query
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return nil }

        var bestHeading: MarkdownHeading?
        var bestScore = 0
        for h in headings {
            let subtree = lines[h.lineIndex..<h.endLineIndex].joined(separator: "\n")
            let hits = terms.reduce(0) { acc, term in
                acc + (subtree.range(of: term, options: .caseInsensitive) != nil ? 1 : 0)
            }
            if hits > 0 {
                // Prefer subtrees matching more distinct query terms, and deeper (more specific) nested headings on ties.
                let score = hits * 10 + h.level
                if score >= bestScore {
                    bestScore = score
                    bestHeading = h
                }
            }
        }
        return bestHeading?.rawLine
    }

    private static func matchHeading(
        _ rawQuery: String,
        in headings: [MarkdownHeading],
        sectionSlug: String
    ) throws -> MarkdownHeading {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BinderError.invalidOperation("Heading query cannot be empty")
        }

        let explicit = parseATXHeadingLine(trimmed)
        let targetNorm = normalizeHeadingComparisonKey(explicit?.title ?? trimmed)

        let candidates: [MarkdownHeading]
        if let explicit {
            let exactLevel = headings.filter {
                $0.level == explicit.level && normalizeHeadingComparisonKey($0.title) == targetNorm
            }
            if !exactLevel.isEmpty {
                candidates = exactLevel
            } else {
                candidates = headings.filter {
                    $0.level == explicit.level && normalizeHeadingComparisonKey($0.title).hasPrefix(targetNorm)
                }
            }
        } else {
            let subHeadings = headings.filter { $0.level >= 2 && normalizeHeadingComparisonKey($0.title) == targetNorm }
            if !subHeadings.isEmpty {
                candidates = subHeadings
            } else {
                let allExact = headings.filter { normalizeHeadingComparisonKey($0.title) == targetNorm }
                if !allExact.isEmpty {
                    candidates = allExact
                } else {
                    // Fall back to unambiguous case-insensitive prefix match (e.g. "1. Version Propagation" or "Hatz M365")
                    candidates = headings.filter {
                        $0.level >= 2 && normalizeHeadingComparisonKey($0.title).hasPrefix(targetNorm)
                    }
                }
            }
        }

        if candidates.isEmpty {
            throw BinderError.headingNotFound(
                section: sectionSlug,
                heading: trimmed,
                available: headings.map(\.rawLine)
            )
        }
        if candidates.count > 1 {
            throw BinderError.headingAmbiguous(section: sectionSlug, heading: trimmed, count: candidates.count)
        }
        return candidates[0]
    }

    private static func parseATXHeadingLine(_ trimmedLine: String) -> (level: Int, title: String)? {
        var hashes = 0
        for ch in trimmedLine {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard (1...6).contains(hashes) else { return nil }
        let afterHashes = trimmedLine.dropFirst(hashes)
        guard afterHashes.first == " " || afterHashes.first == "\t" else { return nil }
        var title = afterHashes.trimmingCharacters(in: .whitespaces)
        // Strip optional trailing ATX closing hashes (`## Title ##`)
        while title.hasSuffix("#") {
            let dropped = String(title.dropLast())
            if dropped.isEmpty || dropped.last == " " || dropped.last == "\t" {
                title = dropped.trimmingCharacters(in: .whitespaces)
                break
            } else {
                title = dropped
            }
        }
        guard !title.isEmpty else { return nil }
        return (hashes, title)
    }

    private static func normalizeHeadingComparisonKey(_ title: String) -> String {
        let stripped = title.replacingOccurrences(of: "`", with: "")
        return stripped
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    private static func docLineIsWithin(_ line: Int, heading: MarkdownHeading) -> Bool {
        heading.lineIndex <= line && line < heading.endLineIndex
    }

    private static func stripHighlightBrackets(_ text: String) -> String {
        text
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
    }

    private static func trimLeadingAndTrailingEllipsis(_ text: String) -> String {
        var result = text
        while result.hasPrefix("…") {
            result.removeFirst()
        }
        while result.hasSuffix("…") {
            result.removeLast()
        }
        return result
    }

    private static func trimVerticalNewlines(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func isListLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("- ") || t.hasPrefix("* ") || t.hasPrefix("+ ") {
            return true
        }
        // Numbered list item like `1. Foo`
        if let dotIdx = t.firstIndex(of: "."), dotIdx > t.startIndex {
            let prefix = t[..<dotIdx]
            let after = t[t.index(after: dotIdx)...]
            if prefix.allSatisfy({ $0.isASCII && $0.isNumber }) && after.hasPrefix(" ") {
                return true
            }
        }
        return false
    }

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic"]

    /// Appends (or prepends when `position == "top"`) a clip's text or markdown media link to a section
    /// with an invisible provenance marker `<!-- clip:<id> -->`.
    /// Wraps link destinations containing spaces in `<...>` per CommonMark.
    public static func appendClip(_ clip: Clip, to sectionContent: String, position: String? = nil) -> String {
        var block = "<!-- clip:\(clip.id) -->\n"
        if let note = clip.note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            block += "> \(note)\n\n"
        }

        if clip.kind == .file, let fileRef = clip.file, !fileRef.isEmpty {
            let url = URL(fileURLWithPath: fileRef)
            let name = clip.sourceTitle ?? url.lastPathComponent
            let relPath = fileRef.hasPrefix("/") ? fileRef : "../\(fileRef)"
            let formattedDest = relPath.contains(" ") ? "<\(relPath)>" : relPath
            if imageExtensions.contains(url.pathExtension.lowercased()) {
                block += "![\(name)](\(formattedDest))"
            } else {
                block += "[\(name)](\(formattedDest))"
            }
        } else {
            block += clip.body.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let trimmedExisting = sectionContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedExisting.isEmpty {
            return block + "\n"
        }
        if position?.lowercased() == "top" {
            // Insert right after a leading H1 title if present, otherwise at the very top.
            let lines = trimmedExisting.components(separatedBy: "\n")
            if let first = lines.first, first.hasPrefix("# ") {
                let rest = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if rest.isEmpty {
                    return first + "\n\n" + block + "\n"
                }
                return first + "\n\n" + block + "\n\n" + rest + "\n"
            }
            return block + "\n\n" + trimmedExisting + "\n"
        }
        return trimmedExisting + "\n\n" + block + "\n"
    }

    /// Removes filed attachment references for a clip (`<!-- clip:<id> -->` marker, optional clip blockquote note
    /// immediately preceding the file link, and the markdown link/image pointing to `fileRef`) without disturbing
    /// surrounding prose or headings.
    public static func removeFileReference(clipID: String?, fileRef: String?, from sectionContent: String) -> String {
        let marker = clipID.map { "<!-- clip:\($0) -->" }
        var linkTargets: [String] = []
        if let fileRef, !fileRef.isEmpty {
            let relPath = fileRef.hasPrefix("/") ? fileRef : "../\(fileRef)"
            linkTargets.append("(\(relPath))")
            linkTargets.append("(<\(relPath)>)")
        }

        func isMatchingFileLink(_ line: String) -> Bool {
            guard !linkTargets.isEmpty else { return false }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("[") || trimmed.hasPrefix("![") else { return false }
            return linkTargets.contains { trimmed.hasSuffix($0) }
        }

        let lines = sectionContent.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var keep = Array(repeating: true, count: lines.count)

        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if let marker, trimmed == marker {
                keep[i] = false
                // Check if a clip blockquote note + matching file link (or direct file link) immediately follows.
                var j = i + 1
                var noteIndices: [Int] = []
                while j < lines.count {
                    let nextTrimmed = lines[j].trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty {
                        j += 1
                        continue
                    }
                    if nextTrimmed.hasPrefix("> ") && noteIndices.isEmpty {
                        noteIndices.append(j)
                        j += 1
                        continue
                    }
                    if isMatchingFileLink(nextTrimmed) {
                        for n in noteIndices { keep[n] = false }
                        keep[j] = false
                        i = j
                    }
                    break
                }
            } else if isMatchingFileLink(trimmed) {
                keep[i] = false
            }
            i += 1
        }

        var resultLines: [String] = []
        var blankRun = 0
        for idx in lines.indices where keep[idx] {
            let line = lines[idx]
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                blankRun += 1
                if blankRun <= 1 && !resultLines.isEmpty {
                    resultLines.append("")
                }
            } else {
                blankRun = 0
                resultLines.append(line)
            }
        }
        while resultLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            resultLines.removeLast()
        }
        guard !resultLines.isEmpty else { return "" }
        return resultLines.joined(separator: "\n") + "\n"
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

        var fenceTracker = MarkdownFenceTracker()
        for line in lines {
            let insideFence = fenceTracker.processLine(line)
            if !insideFence, let date = extractLogHeadingDate(from: line) {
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
