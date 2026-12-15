import Foundation

public enum DeleteTarget: Codable, Sendable, Equatable {
    case section(String)
    case clip(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if raw.hasPrefix("section:") {
            self = .section(String(raw.dropFirst("section:".count)))
        } else if raw.hasPrefix("clip:") {
            self = .clip(String(raw.dropFirst("clip:".count)))
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Delete target must start with 'section:' or 'clip:', got '\(raw)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .section(let slug):
            try container.encode("section:\(slug)")
        case .clip(let id):
            try container.encode("clip:\(id)")
        }
    }
}

public enum ProposalOperation: Codable, Sendable, Equatable {
    case addClip(text: String, source: String?, note: String?)
    case fileClip(clipID: String, section: String, position: String?)
    case archiveClips(clipIDs: [String])
    case createSection(title: String, after: String?, style: SectionStyle? = nil, content: String? = nil)
    case updateSection(section: String, baseVersion: String, content: String?, edits: [SectionEdit]?)
    case reorderSections(order: [String])
    case delete(target: DeleteTarget, baseVersion: String?)

    public var opName: String {
        switch self {
        case .addClip: return "add_clip"
        case .fileClip: return "file_clip"
        case .archiveClips: return "archive_clips"
        case .createSection: return "create_section"
        case .updateSection: return "update_section"
        case .reorderSections: return "reorder_sections"
        case .delete: return "delete"
        }
    }

    /// Sections touched by this operation, used to enforce `section.<slug>` policy overrides.
    public var touchedSections: [String] {
        switch self {
        case .fileClip(_, let section, _):
            return [section]
        case .updateSection(let section, _, _, _):
            return [section]
        case .delete(let target, _):
            if case .section(let slug) = target {
                return [slug]
            }
            return []
        case .addClip, .archiveClips, .createSection, .reorderSections:
            return []
        }
    }

    private enum CodingKeys: String, CodingKey {
        case op
        case text, source, note
        case clipID = "clip_id"
        case clipIDs = "clip_ids"
        case section, position, title, after, style
        case baseVersion = "base_version"
        case content, edits, order, target
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let op = try c.decode(String.self, forKey: .op)
        switch op {
        case "add_clip":
            self = .addClip(
                text: try c.decode(String.self, forKey: .text),
                source: try c.decodeIfPresent(String.self, forKey: .source),
                note: try c.decodeIfPresent(String.self, forKey: .note)
            )
        case "file_clip":
            self = .fileClip(
                clipID: try c.decode(String.self, forKey: .clipID),
                section: try c.decode(String.self, forKey: .section),
                position: try c.decodeIfPresent(String.self, forKey: .position)
            )
        case "archive_clips":
            self = .archiveClips(clipIDs: try c.decode([String].self, forKey: .clipIDs))
        case "create_section":
            self = .createSection(
                title: try c.decode(String.self, forKey: .title),
                after: try c.decodeIfPresent(String.self, forKey: .after),
                style: try c.decodeIfPresent(SectionStyle.self, forKey: .style),
                content: try c.decodeIfPresent(String.self, forKey: .content)
            )
        case "update_section":
            self = .updateSection(
                section: try c.decode(String.self, forKey: .section),
                baseVersion: try c.decode(String.self, forKey: .baseVersion),
                content: try c.decodeIfPresent(String.self, forKey: .content),
                edits: try c.decodeIfPresent([SectionEdit].self, forKey: .edits)
            )
        case "reorder_sections":
            self = .reorderSections(order: try c.decode([String].self, forKey: .order))
        case "delete":
            self = .delete(
                target: try c.decode(DeleteTarget.self, forKey: .target),
                baseVersion: try c.decodeIfPresent(String.self, forKey: .baseVersion)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .op,
                in: c,
                debugDescription: "Unknown proposal operation '\(op)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(opName, forKey: .op)
        switch self {
        case .addClip(let text, let source, let note):
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(source, forKey: .source)
            try c.encodeIfPresent(note, forKey: .note)
        case .fileClip(let clipID, let section, let position):
            try c.encode(clipID, forKey: .clipID)
            try c.encode(section, forKey: .section)
            try c.encodeIfPresent(position, forKey: .position)
        case .archiveClips(let clipIDs):
            try c.encode(clipIDs, forKey: .clipIDs)
        case .createSection(let title, let after, let style, let content):
            try c.encode(title, forKey: .title)
            try c.encodeIfPresent(after, forKey: .after)
            try c.encodeIfPresent(style, forKey: .style)
            try c.encodeIfPresent(content, forKey: .content)
        case .updateSection(let section, let baseVersion, let content, let edits):
            try c.encode(section, forKey: .section)
            try c.encode(baseVersion, forKey: .baseVersion)
            try c.encodeIfPresent(content, forKey: .content)
            try c.encodeIfPresent(edits, forKey: .edits)
        case .reorderSections(let order):
            try c.encode(order, forKey: .order)
        case .delete(let target, let baseVersion):
            try c.encode(target, forKey: .target)
            try c.encodeIfPresent(baseVersion, forKey: .baseVersion)
        }
    }
}

public struct ProposalRequest: Codable, Sendable, Equatable {
    public var id: String
    public var project: String
    public var agent: String
    public var reason: String
    public var ops: [ProposalOperation]
    public var created: Date

    public init(
        id: String = BinderUtilities.generateShortID(length: 8, prefix: "p_"),
        project: String,
        agent: String,
        reason: String,
        ops: [ProposalOperation],
        created: Date = Date()
    ) {
        self.id = id
        self.project = project
        self.agent = agent
        self.reason = reason
        self.ops = ops
        self.created = created
    }
}

public enum ProposalStatus: String, Codable, Sendable, Equatable {
    case pending
    case applied
    case rejected
    case deferred
    case stale
    case expired
    case failed
}

public struct CreatedSectionInfo: Codable, Sendable, Equatable {
    public var slug: String
    public var title: String
    public var baseVersion: String

    private enum CodingKeys: String, CodingKey {
        case slug, title
        case baseVersion = "base_version"
    }

    public init(slug: String, title: String, baseVersion: String) {
        self.slug = slug
        self.title = title
        self.baseVersion = baseVersion
    }
}

public struct ProposalResult: Codable, Sendable, Equatable {
    public var id: String
    public var status: ProposalStatus
    public var note: String?
    public var commitHash: String?
    public var decidedAt: Date
    public var error: String?
    public var createdClips: [String]?
    public var createdSections: [CreatedSectionInfo]?

    public init(
        id: String,
        status: ProposalStatus,
        note: String? = nil,
        commitHash: String? = nil,
        decidedAt: Date = Date(),
        error: String? = nil,
        createdClips: [String]? = nil,
        createdSections: [CreatedSectionInfo]? = nil
    ) {
        self.id = id
        self.status = status
        self.note = note
        self.commitHash = commitHash
        self.decidedAt = decidedAt
        self.error = error
        self.createdClips = createdClips
        self.createdSections = createdSections
    }
}

public enum PolicyEvaluator {
    /// Returns the strictest PolicyLevel across all operations and touched sections.
    /// Counts `add_clip` operations in BOTH the recent 1-hour history AND the current request so a single
    /// batched proposal cannot bypass `clipBurstLimit`.
    public static func effectivePolicy(
        for request: ProposalRequest,
        policies: ProjectPolicies,
        recentAutoAppliedClips: Int = 0,
        clipBurstLimit: Int = 20
    ) -> PolicyLevel {
        let clipsInRequest = request.ops.reduce(0) { count, op in
            if case .addClip = op { return count + 1 }
            return count
        }
        let exceedsBurst = (recentAutoAppliedClips + clipsInRequest) > clipBurstLimit

        var strictest: PolicyLevel = .apply
        for op in request.ops {
            var opLevel = policies.policy(forOperation: op.opName)
            if case .addClip = op, opLevel == .apply, exceedsBurst {
                opLevel = .ask
            }
            if opLevel > strictest {
                strictest = opLevel
            }
            for slug in op.touchedSections {
                if let sectionLevel = policies.policy(forSection: slug), sectionLevel > strictest {
                    strictest = sectionLevel
                }
            }
        }
        return strictest
    }
}

public enum PolicyDecision: Sendable, Equatable {
    case autoApply
    case requireReview(PolicyLevel)
}

public struct TrustGrant: Sendable, Equatable, Identifiable {
    public var id: String { "\(agent)::\(project)::\(opName)" }
    public var agent: String
    public var project: String
    public var opName: String
    public var expiresAt: Date

    public init(agent: String, project: String, opName: String, expiresAt: Date) {
        self.agent = agent
        self.project = project
        self.opName = opName
        self.expiresAt = expiresAt
    }

    public func remainingSeconds(from now: Date = Date()) -> Int {
        max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }
}

/// Pure, testable policy engine managing project-scoped 1-hour trust windows and auto-applied clip burst limits.
public struct ProposalPolicyEngine: Sendable {
    public let clipBurstLimit: Int
    public let trustDuration: TimeInterval
    private var recentAutoClipTimestamps: [String: [Date]] = [:]
    private var trustWindows: [String: TrustGrant] = [:]

    public init(clipBurstLimit: Int = 20, trustDuration: TimeInterval = 3600) {
        self.clipBurstLimit = clipBurstLimit
        self.trustDuration = trustDuration
    }

    public mutating func evaluate(
        request: ProposalRequest,
        policies: ProjectPolicies,
        now: Date = Date()
    ) -> PolicyDecision {
        let recentCount = countRecentAutoClips(for: request.agent, now: now)
        let effective = PolicyEvaluator.effectivePolicy(
            for: request,
            policies: policies,
            recentAutoAppliedClips: recentCount,
            clipBurstLimit: clipBurstLimit
        )
        switch effective {
        case .apply:
            return .autoApply
        case .ask:
            if isTrusted(request: request, now: now) {
                return .autoApply
            }
            return .requireReview(.ask)
        case .alwaysAsk:
            return .requireReview(.alwaysAsk)
        }
    }

    /// Grants a 1-hour trust window scoped to `(agent, project, opName)` for `.ask` proposals only.
    public mutating func grantTrust(for request: ProposalRequest, policy: PolicyLevel, now: Date = Date()) {
        guard policy == .ask else { return }
        let expiry = now.addingTimeInterval(trustDuration)
        for op in request.ops {
            let grant = TrustGrant(agent: request.agent, project: request.project, opName: op.opName, expiresAt: expiry)
            trustWindows[grant.id] = grant
        }
    }

    public func activeTrustGrants(forProject project: String? = nil, now: Date = Date()) -> [TrustGrant] {
        trustWindows.values
            .filter { grant in
                grant.expiresAt > now && (project == nil || grant.project == project)
            }
            .sorted { lhs, rhs in
                if lhs.project != rhs.project { return lhs.project < rhs.project }
                if lhs.agent != rhs.agent { return lhs.agent < rhs.agent }
                return lhs.opName < rhs.opName
            }
    }

    public mutating func revokeTrust(id: String) {
        trustWindows.removeValue(forKey: id)
    }

    public mutating func revokeAllTrust(forProject project: String? = nil) {
        if let project {
            trustWindows = trustWindows.filter { $0.value.project != project }
        } else {
            trustWindows.removeAll()
        }
    }

    public mutating func pruneExpiredTrust(now: Date = Date()) {
        trustWindows = trustWindows.filter { $0.value.expiresAt > now }
    }

    public mutating func recordApplied(_ request: ProposalRequest, now: Date = Date()) {
        let clipOps = request.ops.reduce(0) { acc, op in
            if case .addClip = op { return acc + 1 }
            return acc
        }
        guard clipOps > 0 else { return }
        recentAutoClipTimestamps[request.agent, default: []].append(contentsOf: Array(repeating: now, count: clipOps))
    }

    public func isTrusted(request: ProposalRequest, now: Date = Date()) -> Bool {
        guard !request.ops.isEmpty else { return false }
        return request.ops.allSatisfy { op in
            if let grant = trustWindows[trustKey(agent: request.agent, project: request.project, opName: op.opName)] {
                return grant.expiresAt > now
            }
            return false
        }
    }

    private mutating func countRecentAutoClips(for agent: String, now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-3600)
        let kept = (recentAutoClipTimestamps[agent] ?? []).filter { $0 > cutoff }
        recentAutoClipTimestamps[agent] = kept
        return kept.count
    }

    private func trustKey(agent: String, project: String, opName: String) -> String {
        "\(agent)::\(project)::\(opName)"
    }
}
