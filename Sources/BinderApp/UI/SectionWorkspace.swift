import BinderCore
import SwiftUI

enum EditorMode: String, CaseIterable {
    case edit = "Edit"
    case split = "Split"
    case preview = "Preview"

    var symbol: String {
        switch self {
        case .edit: "pencil"
        case .split: "rectangle.split.2x1"
        case .preview: "eye"
        }
    }
}

struct SectionWorkspace: View {
    let section: SectionContent
    let projectURL: URL
    let estimator: TokenEstimator
    let dirty: Bool
    let conflict: Bool
    @Binding var mode: EditorMode
    @Binding var markdown: String
    let save: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GeometryReader { proxy in
                let layout = proxy.size.width >= 640
                    ? AnyLayout(HStackLayout(spacing: 0))
                    : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    if mode != .preview {
                        TextEditor(text: $markdown)
                            .accessibilityLabel(Text(section.title))
                            .font(.system(size: 14, design: .monospaced))
                            .lineSpacing(4)
                            .scrollContentBackground(.hidden)
                            .padding(16)
                            .background(Color(nsColor: .textBackgroundColor))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    if mode == .split { Divider() }
                    if mode != .edit {
                        WorkspacePreview(markdown: markdown, projectURL: projectURL, live: mode == .split)
                            .id(projectURL.appendingPathComponent(section.slug))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .background(Color(nsColor: .controlBackgroundColor))
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            Divider()
            HStack(spacing: 8) {
                if conflict {
                    Label("Changed on disk", systemImage: "exclamationmark.triangle")
                } else if dirty {
                    Label("Unsaved", systemImage: "circle.fill")
                } else {
                    Label("Saved", systemImage: "checkmark.circle")
                }
                Spacer(minLength: 4)
                DraftStatistics(markdown: markdown, estimator: estimator)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(.bar)
        }
        .frame(minWidth: 370, maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(section.title).font(.title3.weight(.semibold)).lineLimit(1)
                Text(section.slug + ".md").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            .help(section.title)
            Spacer(minLength: 0)
            Picker("Editor mode", selection: $mode) {
                ForEach(EditorMode.allCases, id: \.self) { choice in
                    Image(systemName: choice.symbol)
                        .accessibilityLabel(Text(choice.rawValue))
                        .help(choice.rawValue)
                        .tag(choice)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 112)
            Button("Save", action: save)
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(!dirty || conflict)
                .help(conflict ? "Resolve the change on disk before saving" : "Save section (⌘S)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

private struct WorkspacePreview: View {
    let markdown: String
    let projectURL: URL
    let live: Bool
    @State private var rendered: String?

    var body: some View {
        SectionMarkdownPreview(markdown: live ? (rendered ?? markdown) : markdown, projectURL: projectURL)
            .task(id: markdown) {
                if live && rendered != nil {
                    do { try await Task.sleep(for: .milliseconds(180)) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                rendered = markdown
            }
    }
}

private struct DraftStatistics: View {
    let markdown: String
    let estimator: TokenEstimator
    @State private var words = 0
    @State private var tokens = 0

    var body: some View {
        Text("\(words.formatted()) words  ·  ~\(tokens.formatted()) tokens")
            .monospacedDigit()
            .task(id: markdown) {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
                let text = markdown
                let counter = estimator
                let counts = await Task.detached(priority: .utility) {
                    (text.split(whereSeparator: { $0.isWhitespace }).count, counter.estimate(text))
                }.value
                guard !Task.isCancelled else { return }
                (words, tokens) = counts
            }
    }
}
