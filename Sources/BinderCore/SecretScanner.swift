import Foundation

public struct SecretFinding: Codable, Sendable, Equatable {
    public var location: String
    public var kind: String
    public var maskedPreview: String

    private enum CodingKeys: String, CodingKey {
        case location
        case kind
        case maskedPreview = "masked_preview"
    }

    public init(location: String, kind: String, maskedPreview: String) {
        self.location = location
        self.kind = kind
        self.maskedPreview = maskedPreview
    }
}

/// Deterministic, zero-dependency pre-commit secret scanner shared by `binder-mcp`, `ProposalApplier`, and `BinderApp`.
public enum SecretScanner {
    private struct Rule: Sendable {
        let kind: String
        let pattern: String
        let valueGroup: Int
        let checkPlaceholder: Bool
        let minimumEntropy: Double?
    }

    private static let rules: [Rule] = [
        Rule(
            kind: "Anthropic API key",
            pattern: #"\bsk-ant-[A-Za-z0-9\-_]{20,}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "API secret key",
            pattern: #"\bsk-(?!ant-)(?:proj-|live-|test-|svcacct-)?[A-Za-z0-9\-_]{20,}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: 3.0
        ),
        Rule(
            kind: "GitHub personal access token",
            pattern: #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "GitHub fine-grained token",
            pattern: #"\bgithub_pat_[A-Za-z0-9_]{30,}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "Slack token",
            pattern: #"\bxox[baprs]-[A-Za-z0-9\-]{20,}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "AWS access key ID",
            pattern: #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "Google API key",
            pattern: #"\bAIza[0-9A-Za-z\-_]{35}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "Private key block",
            pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
            valueGroup: 0,
            checkPlaceholder: false,
            minimumEntropy: nil
        ),
        Rule(
            kind: "Bearer token",
            pattern: #"\bBearer\s+([A-Za-z0-9\-_\.~+/]{24,}=*)"#,
            valueGroup: 1,
            checkPlaceholder: true,
            minimumEntropy: 3.0
        ),
        Rule(
            kind: "HTTP Basic credentials",
            pattern: #"\bBasic\s+([A-Za-z0-9+/]{20,}={0,2})\b"#,
            valueGroup: 1,
            checkPlaceholder: true,
            minimumEntropy: 3.0
        ),
        Rule(
            kind: "JSON Web Token",
            pattern: #"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{16,}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "BitLocker recovery key",
            pattern: #"\b\d{6}(?:-\d{6}){7}\b"#,
            valueGroup: 0,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "Connection string password",
            pattern: #"\b(?:postgres|postgresql|mysql|mongodb(?:\+srv)?|redis|rediss|amqp|amqps|mssql)://[^:\s/@]+:([^@\s"'`]{8,})@"#,
            valueGroup: 1,
            checkPlaceholder: true,
            minimumEntropy: nil
        ),
        Rule(
            kind: "High-entropy secret assignment",
            pattern: #"(?i)\b(?:api[_-]?key|client[_-]?secret|private[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|secret[_-]?key|password|passwd)\b\s*[:=]\s*["']?([A-Za-z0-9\-_\.~+/!#$%^&*]{16,})["']?"#,
            valueGroup: 1,
            checkPlaceholder: true,
            minimumEntropy: 3.4
        )
    ]

    private static let placeholderMarkers: [String] = [
        "redacted", "placeholder", "your_", "example", "changeme",
        "dummy", "sample", "xxxx", "****", "<secret", "<token", "<key", "<password"
    ]

    /// Scans freeform text and returns all distinct high-confidence secret findings (with masked previews).
    public static func scanText(_ text: String, location: String = "text") -> [SecretFinding] {
        guard !text.isEmpty else { return [] }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        var matchedRanges: [NSRange] = []
        var findings: [SecretFinding] = []

        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: []) else {
                continue
            }
            let matches = regex.matches(in: text, options: [], range: fullRange)
            for match in matches {
                let targetRange = (rule.valueGroup < match.numberOfRanges)
                    ? match.range(at: rule.valueGroup)
                    : match.range
                guard targetRange.location != NSNotFound, targetRange.length > 0 else { continue }

                // Skip matches overlapping an already-recorded more specific pattern.
                if matchedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                    continue
                }

                let candidate = nsText.substring(with: targetRange)
                if rule.checkPlaceholder && isLikelyPlaceholder(candidate) {
                    continue
                }
                if let minEntropy = rule.minimumEntropy {
                    // Pure lowercase/uppercase hex digests (e.g. SHA-256 / commit hashes) are not passwords unless prefixed by a token format.
                    if isPureHexDigest(candidate) {
                        continue
                    }
                    if shannonEntropy(of: candidate) < minEntropy {
                        continue
                    }
                }

                matchedRanges.append(match.range)
                findings.append(SecretFinding(
                    location: location,
                    kind: rule.kind,
                    maskedPreview: mask(candidate, kind: rule.kind)
                ))
            }
        }
        return findings
    }

    /// Scans only newly introduced text in a `ProposalOperation` (ignoring `edits[].find` so agents can redact existing leaks).
    public static func scanOperation(_ op: ProposalOperation, index: Int) -> [SecretFinding] {
        let prefix = "ops[\(index)]"
        var findings: [SecretFinding] = []
        switch op {
        case .addClip(let text, _, let note):
            findings.append(contentsOf: scanText(text, location: "\(prefix).text"))
            if let note {
                findings.append(contentsOf: scanText(note, location: "\(prefix).note"))
            }
        case .createSection(_, _, _, let purpose, let content):
            if let purpose {
                findings.append(contentsOf: scanText(purpose, location: "\(prefix).purpose"))
            }
            if let content {
                findings.append(contentsOf: scanText(content, location: "\(prefix).content"))
            }
        case .updateSection(_, _, let content, let edits, let prependAfterTitle, let append, let insertUnderHeading, _):
            if let content {
                findings.append(contentsOf: scanText(content, location: "\(prefix).content"))
            }
            if let edits {
                for (editIdx, edit) in edits.enumerated() {
                    findings.append(contentsOf: scanText(edit.replace, location: "\(prefix).edits[\(editIdx)].replace"))
                }
            }
            if let prependAfterTitle {
                findings.append(contentsOf: scanText(prependAfterTitle, location: "\(prefix).prepend_after_title"))
            }
            if let append {
                findings.append(contentsOf: scanText(append, location: "\(prefix).append"))
            }
            if let insertUnderHeading {
                findings.append(contentsOf: scanText(insertUnderHeading.text, location: "\(prefix).insert_under_heading.text"))
            }
        case .setPreset(_, _, _, let whenToUse, _):
            if let whenToUse {
                findings.append(contentsOf: scanText(whenToUse, location: "\(prefix).when_to_use"))
            }
        case .fileClip, .archiveClips, .reorderSections, .delete:
            break
        }
        return findings
    }

    /// Scans all operations (and reason) of a `ProposalRequest`.
    public static func scanRequest(_ request: ProposalRequest) -> [SecretFinding] {
        var findings = scanText(request.reason, location: "reason")
        for (idx, op) in request.ops.enumerated() {
            findings.append(contentsOf: scanOperation(op, index: idx))
        }
        return findings
    }

    /// Returns a human-readable warning banner message for interactive capture UI, or `nil` if clean.
    public static func detectWarning(in text: String) -> String? {
        guard let first = scanText(text).first else { return nil }
        return "Looks like this selection contains a \(first.kind)."
    }

    private static func isLikelyPlaceholder(_ value: String) -> Bool {
        let lower = value.lowercased()
        if placeholderMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        // Reject trivial all-identical digit/character strings like 000000-000000-...
        let alnum = lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        if Set(alnum).count <= 2 {
            return true
        }
        return false
    }

    private static func isPureHexDigest(_ value: String) -> Bool {
        guard value.count == 32 || value.count == 40 || value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy {
            ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") || ($0 >= "A" && $0 <= "F")
        }
    }

    private static func shannonEntropy(of text: String) -> Double {
        let scalars = Array(text.unicodeScalars)
        guard !scalars.isEmpty else { return 0 }
        var counts: [UnicodeScalar: Int] = [:]
        for s in scalars {
            counts[s, default: 0] += 1
        }
        let total = Double(scalars.count)
        var entropy = 0.0
        for count in counts.values {
            let p = Double(count) / total
            entropy -= p * log2(p)
        }
        return entropy
    }

    private static func mask(_ raw: String, kind: String) -> String {
        if kind == "Private key block" {
            return "-----BEGIN … PRIVATE KEY-----"
        }
        let chars = Array(raw)
        guard chars.count > 10 else { return "••••••••" }
        let prefixLen = min(6, max(3, chars.count / 5))
        let suffixLen = min(4, max(2, chars.count / 6))
        return String(chars.prefix(prefixLen)) + "…" + String(chars.suffix(suffixLen))
    }
}
