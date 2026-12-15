import BinderCore
import Foundation
import MCP

@main
struct BinderMCPMain {
    static func main() async {
        var pinnedProject: String?
        var rootURL: URL?

        var args = Array(CommandLine.arguments.dropFirst())
        while !args.isEmpty {
            let flag = args.removeFirst()
            switch flag {
            case "--project":
                if !args.isEmpty {
                    pinnedProject = args.removeFirst()
                }
            case "--root":
                if !args.isEmpty {
                    rootURL = BinderUtilities.expandPath(args.removeFirst())
                }
            case "--version", "-V":
                print(BinderBuild.current.details)
                return
            case "--help", "-h":
                fputs("Usage: binder-mcp [--version] [--project <slug>] [--root <path>]\n", stderr)
                exit(0)
            default:
                break
            }
        }

        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let service = BinderMCPService(
            rootURL: rootURL,
            pinnedProject: pinnedProject,
            workingDirectory: cwd
        )

        do {
            let server = await service.buildServer()
            let transport = StdioTransport()
            try await server.start(transport: transport) { clientInfo, _ in
                await service.clientIdentity.setName(clientInfo.name)
            }
            await server.waitUntilCompleted()
        } catch {
            fputs("binder-mcp fatal error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
