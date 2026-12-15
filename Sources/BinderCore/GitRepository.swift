import Foundation

public struct GitCommit: Sendable, Equatable {
    public var hash: String
    public var shortHash: String
    public var date: Date
    public var subject: String

    public init(hash: String, shortHash: String, date: Date, subject: String) {
        self.hash = hash
        self.shortHash = shortHash
        self.date = date
        self.subject = subject
    }
}

public struct GitRepository: Sendable {
    // The watcher and UI can hold distinct handles to the same local index.
    private static let writer = NSRecursiveLock()
    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    public func initializeIfNeeded() throws {
        Self.writer.lock()
        defer { Self.writer.unlock() }
        let gitDir = rootURL.appendingPathComponent(".git")
        if !FileManager.default.fileExists(atPath: gitDir.path) {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            _ = try runGit(["init", "-b", "main"])
            if (try? runGit(["config", "user.name"]))?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                _ = try runGit(["config", "user.name", "Binder"])
            }
            if (try? runGit(["config", "user.email"]))?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                _ = try runGit(["config", "user.email", "binder@local"])
            }
        }
    }

    /// Stages ONLY the specified relative paths (supporting adds, edits, and deletions)
    /// and creates one commit. Drops paths that neither exist on disk nor are tracked by git
    /// so filing/archiving/deleting a fresh uncommitted clip never causes a git pathspec error.
    @discardableResult
    public func commit(paths: [String], actor: String, reason: String) throws -> String {
        Self.writer.lock()
        defer { Self.writer.unlock() }
        let uniquePaths = Array(Set(paths)).sorted()
        guard !uniquePaths.isEmpty else {
            throw BinderError.invalidOperation("Cannot commit with no paths")
        }

        try initializeIfNeeded()

        let fm = FileManager.default
        var stageablePaths: [String] = []
        for rel in uniquePaths {
            let absPath = rootURL.appendingPathComponent(rel).path
            if fm.fileExists(atPath: absPath) {
                stageablePaths.append(rel)
            } else if isTracked(path: rel) {
                stageablePaths.append(rel)
            }
        }

        guard !stageablePaths.isEmpty else {
            return (try? headHash()) ?? ""
        }

        _ = try runGit(["add", "-A", "--"] + stageablePaths)

        let staged = try runGit(["diff", "--cached", "--name-only", "--"] + stageablePaths)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !staged.isEmpty else {
            return (try? headHash()) ?? ""
        }

        let message = "[\(actor)] \(reason)"
        _ = try runGit(["commit", "-m", message, "--"] + stageablePaths)
        return try headHash()
    }

    public func isTracked(path relativePath: String) -> Bool {
        guard let output = try? runGit(["ls-files", "--", relativePath]) else {
            return false
        }
        return !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func headHash() throws -> String {
        try runGit(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the list of relative file paths touched by a commit (for Revert confirmations).
    public func touchedFiles(forCommit commitHash: String) -> [String] {
        guard let out = try? runGit(["diff-tree", "--no-commit-id", "--name-only", "-r", commitHash]) else {
            return []
        }
        return out.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    /// Lists recent commits, optionally scoped to a single project folder.
    public func log(projectSlug: String? = nil, limit: Int = 50) throws -> [GitCommit] {
        let gitDir = rootURL.appendingPathComponent(".git")
        guard FileManager.default.fileExists(atPath: gitDir.path) else { return [] }

        var args = ["log", "-n", "\(limit)", "--format=%H%x1f%h%x1f%cI%x1f%s"]
        if let projectSlug {
            args.append("--")
            args.append("\(projectSlug)/")
        }

        let output: String
        do {
            output = try runGit(args)
        } catch BinderError.gitFailed(_, _, let stderr) where stderr.contains("does not have any commits") {
            return []
        }

        var commits: [GitCommit] = []
        for line in output.components(separatedBy: "\n") where !line.isEmpty {
            let parts = line.components(separatedBy: "\u{1f}")
            guard parts.count >= 4 else { continue }
            let date = BinderUtilities.parseISO8601(parts[2]) ?? Date()
            commits.append(GitCommit(
                hash: parts[0],
                shortHash: parts[1],
                date: date,
                subject: parts[3]
            ))
        }
        return commits
    }

    /// Reverts a single commit by creating a new inverse commit.
    @discardableResult
    public func revert(commitHash: String) throws -> String {
        Self.writer.lock()
        defer { Self.writer.unlock() }
        do {
            _ = try runGit(["revert", "--no-edit", commitHash])
            return try headHash()
        } catch {
            _ = try? runGit(["revert", "--abort"])
            throw error
        }
    }

    /// Runs git while concurrently draining stdout and stderr pipes to prevent pipe-buffer deadlocks.
    @discardableResult
    private func runGit(_ arguments: [String]) throws -> String {
        // Another process may briefly hold the index. Never remove its lock or replay a revert.
        var delays = [0.04, 0.10, 0.20].makeIterator()
        while true {
            do {
                return try runGitOnce(arguments)
            } catch BinderError.gitFailed(let command, let status, let message) {
                guard command == "add" || command == "commit",
                      status == 128, message.contains("index.lock"), message.contains("File exists"),
                      let delay = delays.next() else {
                    throw BinderError.gitFailed(command: command, status: status, stderr: message)
                }
                Thread.sleep(forTimeInterval: delay)
            }
        }
    }

    private func runGitOnce(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = rootURL

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw BinderError.ioFailed("Failed to launch git: \(error.localizedDescription)")
        }

        final class Box: @unchecked Sendable {
            var data = Data()
        }
        let outBox = Box()
        let errBox = Box()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        let stdout = String(data: outBox.data, encoding: .utf8) ?? ""
        let stderr = String(data: errBox.data, encoding: .utf8) ?? ""

        guard process.terminationStatus == 0 else {
            throw BinderError.gitFailed(
                command: arguments.first ?? "",
                status: process.terminationStatus,
                stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return stdout
    }
}
