import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A completed MCP call. Deliberately omit prompts, argument dictionaries and response bodies.
public struct AgentActivity: Codable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let client: String
    public let project: String?
    public let tool: String
    public let detail: String?
    public let estimatedTokens: Int?
    public let failed: Bool

    public init(client: String, project: String?, tool: String, detail: String? = nil,
                estimatedTokens: Int? = nil, failed: Bool = false) {
        id = UUID()
        date = Date()
        self.client = Self.label(client)
        self.project = project.map(Self.label)
        self.tool = Self.label(tool)
        self.detail = detail.map(Self.label)
        self.estimatedTokens = estimatedTokens
        self.failed = failed
    }

    private static func label(_ value: String) -> String {
        String(value.prefix(128)).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// A small, local history shared by independent stdio helpers. The lock lives
/// beside the snapshot so atomic replacement never changes the locked inode.
public struct AgentActivityLog: Sendable {
    public struct Snapshot: Codable, Sendable {
        public fileprivate(set) var enabled = true
        public fileprivate(set) var events: [AgentActivity] = []
    }

    private let directory: URL
    private var url: URL { directory.appendingPathComponent("activity.json") }

    public init(store: BinderStore) { directory = store.binderMetaURL }

    public func read() throws -> Snapshot {
        guard FileManager.default.fileExists(atPath: url.path) else { return Snapshot() }
        return try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
    }

    public func record(_ event: AgentActivity) throws {
        try update { state in
            guard state.enabled else { return false }
            state.events.insert(event, at: 0)
            if state.events.count > 500 { state.events.removeLast() }
            return true
        }
    }

    public func setEnabled(_ enabled: Bool) throws {
        try update { $0.enabled = enabled; return true }
    }

    public func clear() throws {
        try update { $0.events.removeAll(); return true }
    }

    private func update(_ change: (inout Snapshot) -> Bool) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent("activity.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BinderError.ioFailed("Cannot open the activity lock.") }
        defer { close(fd) }
        // A stalled helper must not block other MCP clients indefinitely.
        let deadline = ContinuousClock.now + .milliseconds(500)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else {
                throw BinderError.ioFailed("Agent activity is busy. Please try again.")
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        defer { flock(fd, LOCK_UN) }
        var state = try read()
        if change(&state) {
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        }
    }
}
