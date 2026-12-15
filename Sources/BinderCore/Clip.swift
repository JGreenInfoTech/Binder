import Foundation
import Yams

public enum ClipKind: String, Codable, Sendable, Equatable {
    case text
    case file
}

public struct Clip: Sendable, Equatable {
    public var id: String
    public var captured: Date
    public var sourceApp: String?
    public var sourceTitle: String?
    public var sourceURL: String?
    public var kind: ClipKind
    public var file: String?
    public var tokens: Int
    public var tokensExact: Bool
    // Older file clips counted their attachment label, sometimes even with tokens_exact.
    public var fileContentCounted: Bool?
    public var contentTokens: Int? {
        kind == .text || fileContentCounted == true ? tokens : nil
    }
    public var note: String?
    public var body: String

    /// Relative filename inside `inbox/` or `archive/`, e.g. `2026-12-13-k3f9.md`.
    public var filename: String {
        "\(BinderUtilities.formatDatePrefix(captured))-\(id).md"
    }

    public init(
        id: String = BinderUtilities.generateShortID(),
        captured: Date = Date(),
        sourceApp: String? = nil,
        sourceTitle: String? = nil,
        sourceURL: String? = nil,
        kind: ClipKind = .text,
        file: String? = nil,
        tokens: Int = 0,
        tokensExact: Bool = false,
        fileContentCounted: Bool? = nil,
        note: String? = nil,
        body: String
    ) {
        self.id = id
        self.captured = captured
        self.sourceApp = sourceApp
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.kind = kind
        self.file = file
        self.tokens = tokens
        self.tokensExact = tokensExact
        self.fileContentCounted = fileContentCounted
        self.note = note
        self.body = body
    }

    private struct RawFrontmatter: Codable {
        var id: String
        var captured: String
        var source_app: String?
        var source_title: String?
        var source_url: String?
        var kind: ClipKind
        var file: String?
        var tokens: Int
        var tokens_exact: Bool
        var file_content_counted: Bool?
        var note: String?
    }

    public func serialize() throws -> String {
        let raw = RawFrontmatter(
            id: id,
            captured: BinderUtilities.formatISO8601Fractional(captured),
            source_app: sourceApp,
            source_title: sourceTitle,
            source_url: sourceURL,
            kind: kind,
            file: file,
            tokens: tokens,
            tokens_exact: tokensExact,
            file_content_counted: fileContentCounted,
            note: note
        )
        let encoder = YAMLEncoder()
        let yaml = try encoder.encode(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return "---\n\(yaml)\n---\n\(body)"
    }

    public static func parse(from markdown: String) throws -> Clip {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") else {
            throw BinderError.invalidFrontmatter("Missing opening '---' delimiter")
        }
        let afterOpen = normalized.index(normalized.startIndex, offsetBy: 4)
        guard let closeRange = normalized.range(of: "\n---\n", range: afterOpen..<normalized.endIndex)
                ?? normalized.range(of: "\n---", range: afterOpen..<normalized.endIndex) else {
            throw BinderError.invalidFrontmatter("Missing closing '---' delimiter")
        }

        let yamlPart = String(normalized[afterOpen..<closeRange.lowerBound])
        let bodyPart: String
        if closeRange.upperBound < normalized.endIndex {
            bodyPart = String(normalized[closeRange.upperBound...])
        } else {
            bodyPart = ""
        }

        let decoder = YAMLDecoder()
        let raw: RawFrontmatter
        do {
            raw = try decoder.decode(RawFrontmatter.self, from: yamlPart)
        } catch {
            throw BinderError.invalidFrontmatter(error.localizedDescription)
        }

        guard let capturedDate = BinderUtilities.parseISO8601(raw.captured) else {
            throw BinderError.invalidFrontmatter("Invalid ISO-8601 date: \(raw.captured)")
        }

        return Clip(
            id: raw.id,
            captured: capturedDate,
            sourceApp: raw.source_app,
            sourceTitle: raw.source_title,
            sourceURL: raw.source_url,
            kind: raw.kind,
            file: raw.file,
            tokens: raw.tokens,
            tokensExact: raw.tokens_exact,
            fileContentCounted: raw.file_content_counted,
            note: raw.note,
            body: bodyPart
        )
    }
}
