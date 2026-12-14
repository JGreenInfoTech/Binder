import Foundation

/// A local recovery copy. Restoring it never writes to the project section.
public struct SectionDraft: Codable, Equatable, Sendable {
    public let baseVersion: String
    public let content: String

    public init(baseVersion: String, content: String) {
        self.baseVersion = baseVersion
        self.content = content
    }
}

public struct DraftFile: Equatable, Sendable {
    private let url: URL

    public init(directory: URL, project: String, section: String) {
        let key = BinderUtilities.contentHash(for: Data("\(project)\0\(section)".utf8))
        url = directory.appendingPathComponent(key + ".json")
    }

    public func read() throws -> SectionDraft? {
        do {
            return try JSONDecoder().decode(SectionDraft.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    public func write(_ draft: SectionDraft?) throws {
        guard let draft else {
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { return }
            return
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(draft).write(to: url, options: .atomic)
    }
}
