import BinderCore
import SwiftUI
import UniformTypeIdentifiers

struct CapturePanelView: View {
    let appState: BinderAppState
    let onDismiss: () -> Void

    @State private var captureError: String?
    @State private var savedWarning: String?
    @State private var text: String
    @State private var sourceApp: String?
    @State private var sourceTitle: String?
    @State private var fromClipboardFallback: Bool
    @State private var secretWarning: String?
    @State private var attachedFileURL: URL?
    @State private var isFolder: Bool
    @State private var estimateLabel: String?
    @State private var folderDetails: String?
    @State private var attachedImageData: Data?

    @State private var projectQuery: String = ""
    @State private var selectedProjectSlug: String?
    @State private var selectedSectionSlug: String?
    @State private var showSectionPicker: Bool
    @State private var note: String = ""
    @State private var isDropTargeted: Bool = false

    @FocusState private var focusedField: Field?

    private enum Field {
        case projectFilter
        case note
    }

    init(
        appState: BinderAppState,
        initialCapture: CapturedInput?,
        initialFileURL: URL?,
        onDismiss: @escaping () -> Void
    ) {
        self.appState = appState
        self.onDismiss = onDismiss
        _text = State(initialValue: initialCapture?.text ?? "")
        _sourceApp = State(initialValue: initialCapture?.sourceApp)
        _sourceTitle = State(initialValue: initialCapture?.sourceTitle)
        _fromClipboardFallback = State(initialValue: initialCapture?.fromClipboardFallback ?? false)
        _secretWarning = State(initialValue: initialCapture?.secretWarning)
        let fileURL = initialFileURL ?? initialCapture?.fileURL
        _attachedFileURL = State(initialValue: fileURL)
        _isFolder = State(initialValue: fileURL.map { Self.directory($0) } ?? false)
        _attachedImageData = State(initialValue: initialCapture?.imageData)
        _showSectionPicker = State(initialValue: appState.alwaysShowSectionPicker)
        _selectedProjectSlug = State(initialValue: appState.orderedProjectsForPicker.first?.slug)
    }

    private var filteredProjects: [ProjectSummary] {
        let all = appState.orderedProjectsForPicker
        let q = projectQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.slug.localizedCaseInsensitiveContains(q)
        }
    }

    private var activeProjectSlug: String? {
        if let selected = selectedProjectSlug, filteredProjects.contains(where: { $0.slug == selected }) {
            return selected
        }
        return filteredProjects.first?.slug
    }

    private var activeSections: [SectionDefinition] {
        guard let slug = activeProjectSlug else { return [] }
        return appState.sectionsForProject(slug)
    }

    private var hasPayload: Bool {
        attachedFileURL != nil || attachedImageData != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func directory(_ url: URL) -> Bool {
        url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private var tokenLabel: String {
        if attachedImageData != nil { return "Tokens unavailable" }
        if attachedFileURL != nil { return estimateLabel ?? "Counting…" }
        return "~\(appState.store.estimator.estimate(text).formatted()) tok"
    }

    private func countAttachment() async {
        guard let url = attachedFileURL else { return }
        let estimator = appState.store.estimator
        let folder = isFolder
        let worker = Task.detached(priority: .utility) { () -> (Int?, String?) in
            guard folder else { return (estimator.estimateFile(url), nil) }
            guard let result = try? estimator.estimateFolder(url) else {
                return (nil, "Could not read this folder.")
            }
            return (result.counted > 0 ? result.tokens : nil,
                    "\(result.counted.formatted()) files counted · \(result.skipped.formatted()) items skipped")
        }
        let (tokens, details) = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, url == attachedFileURL else { return }
        estimateLabel = tokens.map { "~\($0.formatted()) tok" } ?? "Tokens unavailable"
        folderDetails = details
    }

    private var previewLines: String {
        let lines = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .prefix(4)
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingMD) {
            headerRow

            if let warning = secretWarning {
                secretWarningBanner(warning)
            }

            contentPreview

            if isFolder {
                Text(folderDetails ?? "Scanning readable text files…")
                Text("Local estimate only. No files are imported. Hidden files, common build folders and unsupported formats are excluded.")
                    .font(BinderTheme.captionFont)
                    .foregroundStyle(BinderTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                projectPickerBlock
                if showSectionPicker, !activeSections.isEmpty {
                    sectionPickerRow
                }
                noteField
            }

            if let captureError {
                Text(captureError)
                    .font(BinderTheme.captionFont)
                    .foregroundStyle(BinderTheme.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isFolder {
                HStack {
                    Spacer()
                    Button("Done") { onDismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                footerHints
            }
        }
        .padding(BinderTheme.spacingLG)
        .frame(width: BinderTheme.capturePanelWidth)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusLG))
        .overlay(
            RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusLG)
                .stroke(isDropTargeted ? BinderTheme.accent : BinderTheme.surfaceBorder, lineWidth: isDropTargeted ? 2 : 1)
        )
        .alert("Clip saved", isPresented: Binding(
            get: { savedWarning != nil },
            set: { if !$0 { savedWarning = nil } }
        )) {
            Button("Done") { onDismiss() }
        } message: {
            Text(savedWarning ?? "")
        }
        .task(id: attachedFileURL) { await countAttachment() }
        .onAppear {
            focusedField = .projectFilter
            if selectedSectionSlug == nil {
                selectedSectionSlug = activeSections.first?.slug
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }

    private var headerRow: some View {
        HStack(spacing: BinderTheme.spacingSM) {
            Image(systemName: attachedImageData != nil ? "photo.fill" : (attachedFileURL != nil ? "doc.fill" : "paperclip"))
                .foregroundStyle(BinderTheme.accent)
            Text(isFolder ? "Folder estimate" : attachedImageData != nil ? "Image to Binder" : (attachedFileURL != nil ? "File to Binder" : "Clip to Binder"))
                .font(BinderTheme.titleFont)

            if let app = sourceApp, attachedFileURL == nil {
                Text("· \(app)")
                    .font(BinderTheme.captionFont)
                    .foregroundStyle(BinderTheme.textSecondary)
                    .lineLimit(1)
            }
            if fromClipboardFallback {
                Text("(clipboard)")
                    .font(BinderTheme.captionFont)
                    .foregroundStyle(BinderTheme.textSecondary)
            }

            Spacer()

            Text(tokenLabel)
                .help("Offline estimates cover supported UTF-8 text and source files up to 5 MiB each. For Excel, export sheets as CSV or TSV.")
                .font(BinderTheme.badgeFont)
                .foregroundStyle(BinderTheme.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(BinderTheme.surfaceSecondary, in: Capsule())
        }
    }

    private func secretWarningBanner(_ warning: String) -> some View {
        HStack(spacing: BinderTheme.spacingSM) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(BinderTheme.warningText)
            Text(warning)
                .font(BinderTheme.captionFont)
                .foregroundStyle(BinderTheme.textPrimary)
            Spacer()
            Button("Drop") {
                onDismiss()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(BinderTheme.spacingSM)
        .background(BinderTheme.warningBackground, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
        .overlay(
            RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM)
                .stroke(BinderTheme.warningBorder, lineWidth: 1)
        )
    }

    private var contentPreview: some View {
        Group {
            if let imgData = attachedImageData, let nsImage = NSImage(data: imgData) {
                HStack(spacing: BinderTheme.spacingMD) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 96, maxHeight: 64)
                        .clipShape(RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Clipboard Image (PNG)")
                            .font(BinderTheme.bodyFont.weight(.medium))
                        Text("\(Int(nsImage.size.width)) × \(Int(nsImage.size.height)) · \(ByteCountFormatter.string(fromByteCount: Int64(imgData.count), countStyle: .file))")
                            .font(BinderTheme.captionFont)
                            .foregroundStyle(BinderTheme.textSecondary)
                    }
                    Spacer()
                }
            } else if let fileURL = attachedFileURL {
                HStack(spacing: BinderTheme.spacingSM) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: fileURL.path))
                        .resizable()
                        .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fileURL.lastPathComponent)
                            .font(BinderTheme.bodyFont.weight(.medium))
                            .lineLimit(1)
                        Text(fileURL.deletingLastPathComponent().path)
                            .font(BinderTheme.captionFont)
                            .foregroundStyle(BinderTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                }
            } else if previewLines.isEmpty {
                Text("No selection found. Drop any file here or copy text/image first.")
                    .font(BinderTheme.bodyFont)
                    .foregroundStyle(BinderTheme.textSecondary)
            } else {
                Text(previewLines)
                    .font(BinderTheme.monoFont)
                    .foregroundStyle(BinderTheme.textPrimary)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(BinderTheme.spacingSM)
        .background(BinderTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
    }

    private var projectPickerBlock: some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingXS) {
            TextField("Filter project…", text: $projectQuery)
                .textFieldStyle(.roundedBorder)
                .font(BinderTheme.bodyFont)
                .focused($focusedField, equals: .projectFilter)
                .onSubmit {
                    submitToInbox()
                }

            if filteredProjects.isEmpty {
                HStack {
                    Text(appState.projects.isEmpty ? "No projects yet." : "No matching project.")
                        .font(BinderTheme.captionFont)
                        .foregroundStyle(BinderTheme.textSecondary)
                    Spacer()
                    if !projectQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Create \"\(projectQuery)\"") {
                            let name = projectQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                            appState.createProject(name: name)
                            selectedProjectSlug = appState.selectedProjectSlug
                            projectQuery = ""
                        }
                        .controlSize(.small)
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: BinderTheme.spacingXS) {
                        ForEach(filteredProjects, id: \.slug) { project in
                            let isSelected = activeProjectSlug == project.slug
                            Button {
                                selectedProjectSlug = project.slug
                                selectedSectionSlug = appState.sectionsForProject(project.slug).first?.slug
                            } label: {
                                Text(project.name)
                                    .font(BinderTheme.captionFont.weight(isSelected ? .semibold : .regular))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        isSelected ? BinderTheme.accent.opacity(0.2) : BinderTheme.surfaceSecondary,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().stroke(isSelected ? BinderTheme.accent : BinderTheme.surfaceBorder, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private var sectionPickerRow: some View {
        HStack(spacing: BinderTheme.spacingSM) {
            Text("File straight to:")
                .font(BinderTheme.captionFont)
                .foregroundStyle(BinderTheme.textSecondary)
            Picker("Section", selection: Binding(
                get: { selectedSectionSlug ?? activeSections.first?.slug ?? "" },
                set: { selectedSectionSlug = $0 }
            )) {
                ForEach(activeSections, id: \.slug) { sec in
                    Text(sec.title).tag(sec.slug)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            Spacer()
        }
    }

    private var noteField: some View {
        TextField("Optional note…", text: $note)
            .textFieldStyle(.roundedBorder)
            .font(BinderTheme.bodyFont)
            .focused($focusedField, equals: .note)
            .onSubmit {
                submitToInbox()
            }
    }

    private var footerHints: some View {
        HStack(spacing: BinderTheme.spacingMD) {
            Button("Cancel (Esc)") {
                onDismiss()
            }
            .buttonStyle(.plain)
            .font(BinderTheme.captionFont)
            .foregroundStyle(BinderTheme.textSecondary)

            Spacer()

            if !activeSections.isEmpty {
                Button(showSectionPicker ? "File to Section (⌘↩)" : "To Section… (⌘↩)") {
                    if showSectionPicker {
                        submitToSection()
                    } else {
                        selectedSectionSlug = activeSections.first?.slug
                        showSectionPicker = true
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .controlSize(.small)
                .disabled(activeProjectSlug == nil || !hasPayload)
            }

            Button("Save to Inbox (↩)") {
                submitToInbox()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(activeProjectSlug == nil || !hasPayload)
        }
    }

    private func submitToInbox() {
        submit(section: nil)
    }

    private func submitToSection() {
        guard let section = selectedSectionSlug ?? activeSections.first?.slug else { return }
        submit(section: section)
    }

    private func submit(section: String?) {
        guard !isFolder, let slug = activeProjectSlug, hasPayload, savedWarning == nil else { return }
        do {
            let outcome: BinderAppState.CaptureOutcome
            if let data = attachedImageData {
                outcome = try appState.captureImageData(
                    project: slug, pngData: data, note: note, fileIntoSection: section
                )
            } else if let file = attachedFileURL {
                outcome = try appState.captureFile(
                    project: slug, fileURL: file, note: note, fileIntoSection: section
                )
            } else {
                outcome = try appState.captureText(
                    project: slug, text: text, sourceApp: sourceApp, sourceTitle: sourceTitle,
                    note: note, fileIntoSection: section
                )
            }
            captureError = nil
            switch outcome {
            case .saved: onDismiss()
            case .savedWithWarning(let message): savedWarning = message
            }
        } catch {
            captureError = "Couldn’t save clip. \(error.localizedDescription)"
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let direct = item as? URL {
                url = direct
            } else {
                url = nil
            }
            if let url {
                Task { @MainActor in
                    guard url != self.attachedFileURL else { return }
                    self.attachedImageData = nil
                    self.estimateLabel = nil
                    self.folderDetails = nil
                    self.isFolder = Self.directory(url)
                    self.attachedFileURL = url
                }
            }
        }
        return true
    }
}
