import Foundation
import Yams

public enum SectionStyle: String, Codable, Sendable, Equatable {
    case prose
    case log
}

public struct SectionDefinition: Codable, Sendable, Equatable {
    public var slug: String
    public var title: String
    public var style: SectionStyle?

    public init(slug: String, title: String, style: SectionStyle? = nil) {
        self.slug = slug
        self.title = title
        self.style = style
    }

    public var effectiveStyle: SectionStyle {
        style ?? .prose
    }
}

public enum PolicyLevel: String, Codable, Sendable, Equatable, Comparable {
    case apply
    case ask
    case alwaysAsk = "always_ask"

    private var rank: Int {
        switch self {
        case .apply: return 0
        case .ask: return 1
        case .alwaysAsk: return 2
        }
    }

    public static func < (lhs: PolicyLevel, rhs: PolicyLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct ContextPackInclude: Sendable, Equatable {
    public var slug: String
    public var lastCount: Int?

    public init(slug: String, lastCount: Int? = nil) {
        self.slug = slug
        self.lastCount = lastCount
    }

    /// Parses entries like `"overview"` or `"decisions(last 10)"`.
    public static func parse(_ raw: String) -> ContextPackInclude {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let openIdx = trimmed.firstIndex(of: "("),
              trimmed.hasSuffix(")") else {
            return ContextPackInclude(slug: trimmed, lastCount: nil)
        }
        let slug = String(trimmed[..<openIdx]).trimmingCharacters(in: .whitespaces)
        let innerStart = trimmed.index(after: openIdx)
        let innerEnd = trimmed.index(before: trimmed.endIndex)
        let inner = String(trimmed[innerStart..<innerEnd]).trimmingCharacters(in: .whitespaces).lowercased()

        if inner.hasPrefix("last ") {
            let numStr = inner.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if let count = Int(numStr), count > 0 {
                return ContextPackInclude(slug: slug, lastCount: count)
            }
        }
        return ContextPackInclude(slug: slug, lastCount: nil)
    }

    public var rawSpec: String {
        if let lastCount {
            return "\(slug)(last \(lastCount))"
        }
        return slug
    }
}

public struct ContextPackRecipe: Codable, Sendable, Equatable {
    public var budget: Int
    public var include: [String]
    public var whenToUse: String?

    private enum CodingKeys: String, CodingKey {
        case budget, include
        case whenToUse = "when_to_use"
    }

    public init(budget: Int = 8000, include: [String] = ["overview", "decisions(last 10)", "architecture", "open-questions"], whenToUse: String? = nil) {
        self.budget = budget
        self.include = include
        self.whenToUse = whenToUse
    }

    public var parsedIncludes: [ContextPackInclude] {
        include.map(ContextPackInclude.parse)
    }
}

public struct ProjectPolicies: Sendable, Equatable {
    public var operationRules: [String: PolicyLevel]
    public var sectionRules: [String: PolicyLevel]

    public static let defaultOperationRules: [String: PolicyLevel] = [
        "add_clip": .apply,
        "reorder_sections": .apply,
        "file_clip": .ask,
        "archive_clips": .ask,
        "update_section": .ask,
        "create_section": .ask,
        "delete": .alwaysAsk
    ]

    public init(
        operationRules: [String: PolicyLevel] = ProjectPolicies.defaultOperationRules,
        sectionRules: [String: PolicyLevel] = ["decisions": .alwaysAsk]
    ) {
        self.operationRules = operationRules
        self.sectionRules = sectionRules
    }

    public func policy(forOperation op: String) -> PolicyLevel {
        operationRules[op] ?? Self.defaultOperationRules[op] ?? .ask
    }

    public func policy(forSection slug: String) -> PolicyLevel? {
        sectionRules[slug]
    }

    public func toRawDictionary() -> [String: String] {
        var dict: [String: String] = [:]
        for (op, level) in operationRules {
            dict[op] = level.rawValue
        }
        for (slug, level) in sectionRules {
            dict["section.\(slug)"] = level.rawValue
        }
        return dict
    }

    public static func fromRawDictionary(_ raw: [String: String]) throws -> ProjectPolicies {
        var ops: [String: PolicyLevel] = [:]
        var sections: [String: PolicyLevel] = [:]
        for (key, value) in raw {
            guard let level = PolicyLevel(rawValue: value) else {
                throw BinderError.invalidProjectConfig("Unknown policy level '\(value)' for '\(key)'")
            }
            if key.hasPrefix("section.") {
                let slug = String(key.dropFirst("section.".count))
                sections[slug] = level
            } else {
                ops[key] = level
            }
        }
        return ProjectPolicies(operationRules: ops, sectionRules: sections)
    }
}

public struct ProjectConfig: Sendable, Equatable {
    public var name: String
    public var description: String
    public var repo: String?
    public var preciseTokenCounting: Bool?
    public var sections: [SectionDefinition]
    public var contextPack: ContextPackRecipe
    public var contextPresets: [String: ContextPackRecipe]
    public var policies: ProjectPolicies

    public init(
        name: String,
        description: String = "",
        repo: String? = nil,
        preciseTokenCounting: Bool? = nil,
        sections: [SectionDefinition] = ProjectConfig.defaultSections,
        contextPack: ContextPackRecipe = ContextPackRecipe(),
        contextPresets: [String: ContextPackRecipe] = [:],
        policies: ProjectPolicies = ProjectPolicies()
    ) {
        self.name = name
        self.description = description
        self.repo = repo
        self.preciseTokenCounting = preciseTokenCounting
        self.sections = sections
        self.contextPack = contextPack
        self.contextPresets = contextPresets
        self.policies = policies
    }

    public static let defaultSections: [SectionDefinition] = [
        SectionDefinition(slug: "overview", title: "Overview"),
        SectionDefinition(slug: "decisions", title: "Decisions", style: .log),
        SectionDefinition(slug: "architecture", title: "Architecture"),
        SectionDefinition(slug: "open-questions", title: "Open questions"),
        SectionDefinition(slug: "references", title: "References")
    ]

    private struct RawProjectConfig: Codable {
        var name: String
        var description: String?
        var repo: String?
        var precise_token_counting: Bool?
        var sections: [SectionDefinition]
        var context_pack: ContextPackRecipe?
        var context_presets: [String: ContextPackRecipe]?
        var policies: [String: String]?
    }

    public static func decode(fromYAML yaml: String) throws -> ProjectConfig {
        let decoder = YAMLDecoder()
        let raw: RawProjectConfig
        do {
            raw = try decoder.decode(RawProjectConfig.self, from: yaml)
        } catch {
            throw BinderError.invalidProjectConfig(error.localizedDescription)
        }
        let policies = try ProjectPolicies.fromRawDictionary(raw.policies ?? [:])
        return ProjectConfig(
            name: raw.name,
            description: raw.description ?? "",
            repo: raw.repo,
            preciseTokenCounting: raw.precise_token_counting,
            sections: raw.sections,
            contextPack: raw.context_pack ?? ContextPackRecipe(),
            contextPresets: raw.context_presets ?? [:],
            policies: policies
        )
    }

    public func encodeToYAML() throws -> String {
        let raw = RawProjectConfig(
            name: name,
            description: description,
            repo: repo,
            precise_token_counting: preciseTokenCounting,
            sections: sections,
            context_pack: contextPack,
            context_presets: contextPresets.isEmpty ? nil : contextPresets,
            policies: policies.toRawDictionary()
        )
        let encoder = YAMLEncoder()
        encoder.options.sortKeys = true
        do {
            return try encoder.encode(raw)
        } catch {
            throw BinderError.invalidProjectConfig("Failed to encode project.yaml: \(error.localizedDescription)")
        }
    }
}
