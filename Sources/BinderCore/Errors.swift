import Foundation

public enum BinderError: Error, LocalizedError, Sendable, Equatable {
    case projectNotFound(String)
    case projectAlreadyExists(String)
    case sectionNotFound(project: String, section: String)
    case sectionAlreadyExists(project: String, section: String)
    case clipNotFound(project: String, clipID: String)
    case staleVersion(section: String, expected: String, actual: String)
    case editTargetNotFound(section: String, target: String)
    case editTargetAmbiguous(section: String, target: String, count: Int)
    case headingNotFound(section: String, heading: String, available: [String])
    case headingAmbiguous(section: String, heading: String, count: Int)
    case invalidIdentifier(kind: String, value: String)
    case invalidFrontmatter(String)
    case invalidProjectConfig(String)
    case invalidOperation(String)
    case gitFailed(command: String, status: Int32, stderr: String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .projectNotFound(let slug):
            return "Project not found: \(slug)"
        case .projectAlreadyExists(let slug):
            return "Project already exists: \(slug)"
        case .sectionNotFound(let project, let section):
            return "Section '\(section)' not found in project '\(project)'"
        case .sectionAlreadyExists(let project, let section):
            return "Section '\(section)' already exists in project '\(project)'"
        case .clipNotFound(let project, let clipID):
            return "Clip '\(clipID)' not found in project '\(project)'"
        case .staleVersion(let section, let expected, let actual):
            return "Section '\(section)' changed since it was read (expected \(expected), actual \(actual))"
        case .editTargetNotFound(let section, let target):
            return "Could not find target text in section '\(section)': \(target.prefix(60))"
        case .editTargetAmbiguous(let section, let target, let count):
            return "Target text matched \(count) times in section '\(section)'; provide more surrounding context or set replace_all: true: \(target.prefix(60))"
        case .headingNotFound(let section, let heading, let available):
            let list = available.isEmpty ? "(none)" : available.joined(separator: ", ")
            return "Heading '\(heading)' not found in section '\(section)'. Available headings: \(list)"
        case .headingAmbiguous(let section, let heading, let count):
            return "Heading '\(heading)' matched \(count) times in section '\(section)'; include '#' level prefix to disambiguate"
        case .invalidIdentifier(let kind, let value):
            return "Invalid \(kind) identifier '\(value)' (allowed: letters, digits, '-' and '_')"
        case .invalidFrontmatter(let reason):
            return "Invalid clip frontmatter: \(reason)"
        case .invalidProjectConfig(let reason):
            return "Invalid project.yaml: \(reason)"
        case .invalidOperation(let reason):
            return "Invalid operation: \(reason)"
        case .gitFailed(let command, let status, let stderr):
            return "git \(command) failed (exit \(status)): \(stderr)"
        case .ioFailed(let reason):
            return "I/O error: \(reason)"
        }
    }
}
