import Foundation
import PDFKit

public enum ClipPayload: Sendable, Equatable {
    case text(String)
    case pdfText(String)
    case documentText(text: String, format: String)
    case image(base64: String, mimeType: String)
    case binaryInfo(filename: String, bytes: Int64)
}

public enum ClipMediaReader {
    private static let imageMimeTypes: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "webp": "image/webp",
        "gif": "image/gif"
    ]

    private static let plainTextExtensions: Set<String> = [
        "md", "markdown", "txt", "json", "csv", "tsv", "yaml", "yml",
        "toml", "xml", "html", "css", "js", "ts", "tsx", "jsx",
        "swift", "py", "rb", "go", "rs", "sh", "zsh", "sql", "log"
    ]

    /// Resolves a clip's readable payload:
    /// - Text clips -> `.text`
    /// - PDF file clips -> extracted text via PDFKit
    /// - Office file clips (`.xlsx`, `.docx`) -> native extracted text via `OfficeDocumentExtractor`
    /// - Image file clips -> base64 + MIME type (for MCP image content blocks)
    /// - Plain-text file clips -> file contents
    /// - Other binaries -> filename + size metadata
    public static func readPayload(for clip: Clip, in store: BinderStore, project slug: String) -> ClipPayload {
        guard clip.kind == .file, let fileRef = clip.file, !fileRef.isEmpty else {
            return .text(clip.body)
        }

        let fileURL: URL
        if fileRef.hasPrefix("/") {
            fileURL = URL(fileURLWithPath: fileRef)
        } else {
            fileURL = store.projectURL(for: slug).appendingPathComponent(fileRef)
        }

        let ext = fileURL.pathExtension.lowercased()

        if ext == "pdf" {
            if let doc = PDFDocument(url: fileURL), let extracted = doc.string, !extracted.isEmpty {
                return .pdfText(extracted)
            }
            return .text("[PDF contained no extractable text: \(fileURL.lastPathComponent)]")
        }

        if OfficeDocumentExtractor.supportedExtensions.contains(ext),
           let extracted = OfficeDocumentExtractor.extract(from: fileURL) {
            return .documentText(text: extracted.text, format: extracted.format)
        }

        if let mime = imageMimeTypes[ext], let data = try? Data(contentsOf: fileURL) {
            return .image(base64: data.base64EncodedString(), mimeType: mime)
        }

        if plainTextExtensions.contains(ext), let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            return .text(text)
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return .binaryInfo(filename: fileURL.lastPathComponent, bytes: size)
    }
}
