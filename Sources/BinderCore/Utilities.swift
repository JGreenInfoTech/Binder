import CryptoKit
import Foundation

public enum BinderUtilities {
    private static let idAlphabet = Array("0123456789abcdefghjkmnpqrstvwxyz")

    /// Generates a lowercase alphanumeric identifier (default 8 chars, ~1 trillion space to avoid collisions).
    public static func generateShortID(length: Int = 8, prefix: String = "") -> String {
        var chars = String()
        chars.reserveCapacity(prefix.count + length)
        chars.append(prefix)
        for _ in 0..<length {
            let idx = Int.random(in: 0..<idAlphabet.count)
            chars.append(idAlphabet[idx])
        }
        return chars
    }

    /// Validates project slugs, section slugs, clip IDs, and proposal IDs against path traversal.
    public static func validateIdentifier(_ value: String, kind: String) throws {
        guard !value.isEmpty, value.count <= 128, !value.hasPrefix(".") else {
            throw BinderError.invalidIdentifier(kind: kind, value: value)
        }
        let valid = value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
            || (scalar >= "A" && scalar <= "Z")
            || (scalar >= "0" && scalar <= "9")
            || scalar == "-" || scalar == "_"
        }
        guard valid else {
            throw BinderError.invalidIdentifier(kind: kind, value: value)
        }
    }

    /// Computes a short deterministic hex version hash (8 chars of SHA-256) for optimistic concurrency.
    public static func versionHash(for text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Computes a full SHA-256 hex digest (used for token-cache keys).
    public static func contentHash(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Converts a human title into a filesystem-safe lowercase slug.
    public static func slugify(_ input: String) -> String {
        let lowered = input.lowercased()
        var result = ""
        var lastWasDash = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash && !result.isEmpty {
                result.append("-")
                lastWasDash = true
            }
        }
        while result.hasSuffix("-") {
            result.removeLast()
        }
        return result.isEmpty ? "untitled" : result
    }

    /// Formats a Date as UTC ISO-8601 (`2026-12-13T22:32:08Z`).
    public static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    /// Formats a Date as UTC ISO-8601 with fractional seconds (`2026-12-13T22:32:08.123Z`)
    /// so back-to-back clips captured within the same second preserve strict ordering.
    public static func formatISO8601Fractional(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    /// Parses an ISO-8601 timestamp (with or without fractional seconds).
    public static func parseISO8601(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: string) {
            return d
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }

    /// Formats a Date as `YYYY-MM-DD` in UTC for clip filenames.
    public static func formatDatePrefix(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Writes data atomically using a sibling temporary file + POSIX rename,
    /// ensuring watchers never observe partially written files.
    public static func writeAtomically(_ data: Data, to destination: URL) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let tempName = ".tmp-\(UUID().uuidString)-\(destination.lastPathComponent)"
        let tempURL = parent.appendingPathComponent(tempName)

        do {
            try data.write(to: tempURL, options: [])
            if rename(tempURL.path, destination.path) != 0 {
                let err = errno
                try? fm.removeItem(at: tempURL)
                throw BinderError.ioFailed("rename failed for \(destination.lastPathComponent): \(String(cString: strerror(err)))")
            }
        } catch let error as BinderError {
            throw error
        } catch {
            try? fm.removeItem(at: tempURL)
            throw BinderError.ioFailed("Failed to write \(destination.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Expands a leading `~` to the current user's home directory and standardizes the path.
    public static func expandPath(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    /// Formats a Swift `DecodingError` into an actionable message with field paths instead of
    /// Foundation's generic "The data couldn't be read..." string.
    public static func describeDecodingError(_ error: DecodingError, rootLabel: String = "ops") -> String {
        func formatPath(_ codingPath: [CodingKey]) -> String {
            var result = rootLabel
            for key in codingPath {
                if let idx = key.intValue {
                    result += "[\(idx)]"
                } else {
                    result += result.isEmpty ? key.stringValue : ".\(key.stringValue)"
                }
            }
            return result
        }

        switch error {
        case .keyNotFound(let key, let ctx):
            let path = formatPath(ctx.codingPath)
            return "Invalid \(path): missing required field '\(key.stringValue)'"
        case .typeMismatch(let expectedType, let ctx):
            let path = formatPath(ctx.codingPath)
            return "Invalid \(path): expected \(expectedType) (\(ctx.debugDescription))"
        case .valueNotFound(let expectedType, let ctx):
            let path = formatPath(ctx.codingPath)
            return "Invalid \(path): null value for required \(expectedType)"
        case .dataCorrupted(let ctx):
            let path = formatPath(ctx.codingPath)
            return "Invalid \(path): \(ctx.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }

    /// Returns a normalized `http://` or `https://` URL string if `raw` is a valid web URL, otherwise `nil`.
    public static func parseWebURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return trimmed
    }
}
