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
    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    public func initializeIfNeeded() throws {
        let gitDir = rootURL.appendingPathComponent(".git")
        if !FileManager.default.fileExists(atPath: gitDir.path) {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            _ = try runGit(["init", "-b", "main"])
            // Ensure local author identity exists so commits never fail in clean environments.
            if (try? runGit(["config", "user.name"]))?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                _ = try runGit(["config", "user.name", "Binder"])
            }
            if (try? runGit(["config", "user.email"]))?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                _ = try runGit(["config", "user.email", "binder@local"])
            }
        }
    }

    /// Stages ONLY the specified relative paths (supporting adds, edits, and deletions)
    /// and creates one commit. Never runs an unscoped `git add -A`.
    @discardableResult
    public func commit(paths: [String], actor: String, reason: String) throws -> String {
        let uniquePaths = Array(Set(paths)).sorted()
        guard !uniquePaths.isEmpty else {
            throw BinderError.invalidOperation("Cannot commit with no paths")
        }

        try initializeIfNeeded()
        _ = try runGit(["add", "-A", "--"] + uniquePaths)

        let staged = try runGit(["diff", "--cached", "--name-only", "--"] + uniquePaths)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !staged.isEmpty else {
            return try headHash()
        }

        let message = "[\(actor)] \(reason)"
        _ = try runGit(["commit", "-m", message, "--"] + uniquePaths)
        return try headHash()
    }

    public func headHash() throws -> String {
        try runGit(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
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
        do {
            _ = try runGit(["revert", "--no-edit", commitHash])
            return try headHash()
        } catch {
            // Abort a conflicted revert so the working tree isn't left wedged.
            _ = try? runGit(["revert", "--abort"])
            throw error
        }
    }

    @discardableResult
    private func runGit(_ arguments: [String]) throws -> String {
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

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""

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
