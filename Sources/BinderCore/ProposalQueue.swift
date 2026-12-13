import Darwin
import Foundation

public struct AppLockState: Codable, Sendable, Equatable {
    public var pid: Int32
    public var quietMode: Bool
    public var updatedAt: Date

    public init(pid: Int32 = getpid(), quietMode: Bool = false, updatedAt: Date = Date()) {
        self.pid = pid
        self.quietMode = quietMode
        self.updatedAt = updatedAt
    }
}

/// Holds an advisory `flock` on `.binder/app.lock` while Binder.app is running,
/// allowing `binder-mcp` to detect whether the app is live or in Quiet Mode without IPC,
/// and preventing a second Binder.app instance from processing duplicate proposals.
public final class AppLock {
    private var fd: Int32
    public let lockURL: URL

    private init(fd: Int32, lockURL: URL) {
        self.fd = fd
        self.lockURL = lockURL
    }

    public static func acquire(at lockURL: URL, quietMode: Bool = false) throws -> AppLock {
        let parent = lockURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else {
            throw BinderError.ioFailed("Failed to open app.lock: \(String(cString: strerror(errno)))")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let err = errno
            close(fd)
            throw BinderError.ioFailed("Binder.app lock is already held: \(String(cString: strerror(err)))")
        }

        let lock = AppLock(fd: fd, lockURL: lockURL)
        try lock.update(quietMode: quietMode)
        return lock
    }

    public func update(quietMode: Bool) throws {
        guard fd >= 0 else { return }
        let state = AppLockState(pid: getpid(), quietMode: quietMode, updatedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state)

        lseek(fd, 0, SEEK_SET)
        ftruncate(fd, 0)
        _ = data.withUnsafeBytes { buf in
            write(fd, buf.baseAddress, buf.count)
        }
    }

    /// Idempotent release so calling `release()` explicitly before `deinit` never closes a reused fd twice.
    public func release() {
        guard fd >= 0 else { return }
        let current = fd
        fd = -1
        flock(current, LOCK_UN)
        close(current)
    }

    deinit {
        release()
    }

    /// Non-blocking probe used by `binder-mcp` and second app launches.
    public static func inspect(at lockURL: URL) -> (isRunning: Bool, state: AppLockState?) {
        let fd = open(lockURL.path, O_RDONLY)
        guard fd >= 0 else { return (false, nil) }
        defer { close(fd) }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return (false, nil)
        }

        let data = try? Data(contentsOf: lockURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let state = data.flatMap { try? decoder.decode(AppLockState.self, from: $0) }
        return (true, state)
    }
}

public struct ProposalRecord: Sendable, Equatable, Identifiable {
    public var id: String { request.id }
    public var request: ProposalRequest
    public var result: ProposalResult?

    public init(request: ProposalRequest, result: ProposalResult? = nil) {
        self.request = request
        self.result = result
    }

    public var status: ProposalStatus {
        result?.status ?? .pending
    }
}

/// Atomic file-backed proposal queue in `.binder/proposals/`.
/// `binder-mcp` writes `<id>.request.json`; `Binder.app` writes `<id>.result.json`.
public struct ProposalQueue: Sendable {
    public let proposalsURL: URL

    public init(proposalsURL: URL) {
        self.proposalsURL = proposalsURL
    }

    public func requestURL(for id: String) throws -> URL {
        try BinderUtilities.validateIdentifier(id, kind: "proposal")
        return proposalsURL.appendingPathComponent("\(id).request.json")
    }

    public func resultURL(for id: String) throws -> URL {
        try BinderUtilities.validateIdentifier(id, kind: "proposal")
        return proposalsURL.appendingPathComponent("\(id).result.json")
    }

    private func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }

    private func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    /// Generates a collision-free proposal ID inside `proposalsURL`.
    public func generateUniqueProposalID() -> String {
        let fm = FileManager.default
        for _ in 0..<16 {
            let candidate = BinderUtilities.generateShortID(length: 8, prefix: "p_")
            let reqPath = proposalsURL.appendingPathComponent("\(candidate).request.json").path
            if !fm.fileExists(atPath: reqPath) {
                return candidate
            }
        }
        return "p_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    }

    public func submit(_ request: ProposalRequest) throws {
        let url = try requestURL(for: request.id)
        let data = try makeEncoder().encode(request)
        try BinderUtilities.writeAtomically(data, to: url)
    }

    public func writeResult(_ result: ProposalResult) throws {
        let url = try resultURL(for: result.id)
        let data = try makeEncoder().encode(result)
        try BinderUtilities.writeAtomically(data, to: url)
    }

    public func deleteResult(id: String) throws {
        let url = try resultURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func readRequest(id: String) throws -> ProposalRequest? {
        let url = try requestURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try makeDecoder().decode(ProposalRequest.self, from: data)
    }

    public func readResult(id: String) throws -> ProposalResult? {
        let url = try resultURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try makeDecoder().decode(ProposalResult.self, from: data)
    }

    /// Returns all valid submitted requests that do not yet have a corresponding `.result.json`, oldest first.
    /// Malformed request files are skipped instead of aborting the queue.
    public func listPendingRequests() throws -> [ProposalRequest] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: proposalsURL.path) else { return [] }
        let urls = try fm.contentsOfDirectory(at: proposalsURL, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".request.json") }

        var pending: [ProposalRequest] = []
        let decoder = makeDecoder()
        for url in urls {
            let name = url.lastPathComponent
            let id = String(name.dropLast(".request.json".count))
            guard let resURL = try? resultURL(for: id), !fm.fileExists(atPath: resURL.path) else {
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let req = try? decoder.decode(ProposalRequest.self, from: data) else {
                continue
            }
            pending.append(req)
        }
        return pending.sorted { $0.created < $1.created }
    }

    /// Returns all proposal records (pending, deferred, and decided), newest first.
    public func listAllRecords(limit: Int = 100) throws -> [ProposalRecord] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: proposalsURL.path) else { return [] }
        let urls = try fm.contentsOfDirectory(at: proposalsURL, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".request.json") }

        var records: [ProposalRecord] = []
        let decoder = makeDecoder()
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let req = try? decoder.decode(ProposalRequest.self, from: data) else {
                continue
            }
            let res = try? readResult(id: req.id)
            records.append(ProposalRecord(request: req, result: res))
        }
        return Array(records.sorted { $0.request.created > $1.request.created }.prefix(limit))
    }

    /// Removes decided proposal request/result files older than `olderThanDays` (default 30 days).
    @discardableResult
    public func pruneOldProposals(olderThanDays days: Int = 30, now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: proposalsURL.path),
              let urls = try? fm.contentsOfDirectory(at: proposalsURL, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return 0
        }
        let cutoff = now.addingTimeInterval(-TimeInterval(days * 24 * 60 * 60))
        let decoder = makeDecoder()
        var removed = 0

        for url in urls where url.lastPathComponent.hasSuffix(".request.json") {
            let id = String(url.lastPathComponent.dropLast(".request.json".count))
            guard let resURL = try? resultURL(for: id), fm.fileExists(atPath: resURL.path) else {
                continue // Never prune undecided pending proposals
            }
            let createdDate: Date
            if let data = try? Data(contentsOf: url),
               let req = try? decoder.decode(ProposalRequest.self, from: data) {
                createdDate = req.created
            } else {
                createdDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            }
            if createdDate < cutoff {
                try? fm.removeItem(at: url)
                try? fm.removeItem(at: resURL)
                removed += 1
            }
        }
        return removed
    }
}
