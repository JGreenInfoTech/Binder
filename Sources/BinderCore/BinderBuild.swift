import Foundation

/// A launch-time snapshot shared by the GUI and the bundled stdio helper.
public struct BinderBuild: Sendable {
    public static let current = BinderBuild(executable: Bundle.main.executableURL)

    public let version: String
    public let number: String
    public let channel: String
    public let branch: String
    public let commit: String
    public let builtAt: String

    package init(executable: URL?) {
        var info = [String: String]()
        // A helper reached via ~/.local/bin may not have a main app bundle.
        if let contents = executable?.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent(),
           contents.lastPathComponent == "Contents",
           let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           plist["CFBundleIdentifier"] as? String == "com.jgreeninfotech.binder" {
            info = plist.compactMapValues { $0 as? String }
        }
        version = info["CFBundleShortVersionString"] ?? "0.0.0"
        number = info["CFBundleVersion"] ?? ""
        channel = info["BinderChannel"] ?? "Development"
        branch = info["BinderBranch"] ?? ""
        commit = info["BinderCommit"] ?? ""
        builtAt = info["BinderBuiltAt"] ?? ""
    }

    public var label: String {
        guard !number.isEmpty else { return "Development (unbundled)" }
        return "\(version) \(channel) · Build \(number)"
    }

    public var serverVersion: String {
        let suffix = channel == "Stable" ? "" : "-" + channel.lowercased()
        guard !number.isEmpty else { return version + suffix }
        let revision = commit.isEmpty ? "" : ".g" + commit.prefix(7)
        return "\(version)\(suffix)+\(number)\(revision)"
    }

    public var details: String {
        var lines = ["Binder " + label, "binder-mcp " + serverVersion]
        if !branch.isEmpty { lines.append("Branch: " + branch) }
        if !commit.isEmpty { lines.append("Commit: " + commit) }
        if !builtAt.isEmpty { lines.append("Built: " + builtAt) }
        return lines.joined(separator: "\n")
    }
}
