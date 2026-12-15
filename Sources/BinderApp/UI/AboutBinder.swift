import AppKit
import BinderCore
import SwiftUI

@MainActor
enum AboutBinder {
    private static let window: NSWindow = {
        let window = NSWindow(contentViewController: NSHostingController(rootView: AboutView()))
        window.styleMask = [.titled, .closable]
        window.title = "About Binder"
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }()

    static func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

private struct AboutView: View {
    private let build = BinderBuild.current
    @State private var copied = false

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 72, height: 72)
                .accessibilityHidden(true)
            Text("Binder").font(.largeTitle.bold())
            Text(build.label).font(.headline).foregroundStyle(.secondary)
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                row("Bundled MCP", build.serverVersion)
                if !build.branch.isEmpty { row("Branch", build.branch) }
                if !build.commit.isEmpty { row("Commit", String(build.commit.prefix(7))) }
                if !build.builtAt.isEmpty { row("Built", build.builtAt) }
            }
            .textSelection(.enabled)
            Divider()
            HStack {
                Button(copied ? "Copied" : "Copy Version Info") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(build.details, forType: .string)
                }
                Spacer()
                if let url = URL(string: "https://github.com/JGreenInfoTech/Binder" +
                                 (build.commit.isEmpty ? "" : "/commit/" + build.commit)) {
                    Link("View on GitHub", destination: url)
                }
            }
        }
        .padding(24)
        .frame(width: 420)
        .onDisappear { copied = false }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).font(.callout.monospaced()).lineLimit(2).help(value)
        }
    }
}
