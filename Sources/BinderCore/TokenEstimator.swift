import Foundation

/// Offline token estimator starting at ~3.0 characters per token (calibrated for Claude Opus 4.7+),
/// with support for refining the ratio as exact API counts are observed.
public struct TokenEstimator: Sendable, Equatable {
    public var charsPerToken: Double

    public init(charsPerToken: Double = 3.0) {
        self.charsPerToken = max(1.0, charsPerToken)
    }

    /// Estimates the token count for a piece of text.
    public func estimate(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, Int(ceil(Double(text.count) / charsPerToken)))
    }

    /// Returns a tuned estimator using an exponential moving average against an exact observed count.
    public func tuned(sampleCharCount: Int, exactTokens: Int, weight: Double = 0.25) -> TokenEstimator {
        guard sampleCharCount > 0, exactTokens > 0 else { return self }
        let observedRatio = Double(sampleCharCount) / Double(exactTokens)
        let clamped = min(max(observedRatio, 1.5), 6.0)
        let nextRatio = (1.0 - weight) * charsPerToken + weight * clamped
        return TokenEstimator(charsPerToken: nextRatio)
    }
}

public struct FolderEstimate: Sendable {
    public fileprivate(set) var tokens = 0
    public fileprivate(set) var counted = 0
    public fileprivate(set) var skipped = 0
}

extension TokenEstimator {
    private static let textExtensions: Set<String> = [
        "md", "markdown", "txt", "json", "jsonl", "csv", "tsv", "yaml", "yml",
        "toml", "xml", "html", "css", "js", "ts", "tsx", "jsx", "mjs", "cjs",
        "swift", "py", "rb", "go", "rs", "sh", "zsh", "sql", "log", "java",
        "kt", "c", "cpp", "cc", "h", "hpp", "m", "mm", "cs", "php", "ini", "rst"
    ]

    public func estimateFile(_ url: URL) -> Int? {
        let ext = url.pathExtension.lowercased()
        if OfficeDocumentExtractor.supportedExtensions.contains(ext) {
            guard let extracted = OfficeDocumentExtractor.extract(from: url) else { return nil }
            return estimate(extracted.text)
        }
        let limit = 5 * 1024 * 1024
        guard Self.textExtensions.contains(ext)
                || ["makefile", "dockerfile"].contains(url.lastPathComponent.lowercased()),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.int64Value <= Int64(limit),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        do {
            let data = try file.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit, !data.contains(0),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return estimate(text)
        } catch { return nil }
    }

    public func estimateFolder(_ url: URL) throws -> FolderEstimate {
        let fm = FileManager.default
        guard try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw BinderError.invalidOperation("Select a folder to estimate.")
        }
        let excluded = Set(["node_modules", "build", "dist", "DerivedData", "vendor"])
        var result = FolderEstimate()
        guard let entries = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in
                result.skipped += 1
                return true
            }) else { throw BinderError.ioFailed("Cannot read this folder.") }
        for case let entry as URL in entries {
            try Task.checkCancellation()
            guard let info = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isSymbolicLink != true else {
                result.skipped += 1
                continue
            }
            if info.isDirectory == true {
                if excluded.contains(entry.lastPathComponent) {
                    entries.skipDescendants()
                    result.skipped += 1
                }
            } else if let count = estimateFile(entry) {
                result.tokens += count
                result.counted += 1
            } else {
                result.skipped += 1
            }
        }
        return result
    }
}
