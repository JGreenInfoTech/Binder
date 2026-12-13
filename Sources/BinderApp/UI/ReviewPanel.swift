import AppKit
import BinderCore
import SwiftUI

@MainActor
final class ReviewPanelController {
    private var panel: FloatingCapturePanel?
    private let watcher: ProposalWatcher

    init(watcher: ProposalWatcher) {
        self.watcher = watcher
    }

    func show() {
        guard !watcher.pendingItems.isEmpty else {
            close()
            return
        }
        if let existing = panel {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let width: CGFloat = 460
        let height: CGFloat = 480
        let panel = FloatingCapturePanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height))
        panel.onEscape = { [weak self] in self?.close() }

        let view = ReviewPanelView(
            watcher: watcher,
            onClose: { [weak self] in self?.close() }
        )
        panel.contentView = NSHostingView(rootView: view)

        positionTopRight(panel, width: width, height: height)
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
    }

    private func positionTopRight(_ panel: NSPanel, width: CGFloat, height: CGFloat) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else {
            panel.center()
            return
        }
        let x = visible.maxX - width - 18
        let y = visible.maxY - height - 18
        panel.setFrameOrigin(NSPoint(x: x, y: max(visible.minY + 20, y)))
    }
}

struct ReviewPanelView: View {
    let watcher: ProposalWatcher
    let onClose: () -> Void

    @State private var currentIndex: Int = 0
    @State private var reviewerNote: String = ""
    @State private var trustForOneHour: Bool = false
    @State private var isEditing: Bool = false
    @State private var editedText: String = ""

    private var currentItem: PendingProposalItem? {
        guard !watcher.pendingItems.isEmpty else { return nil }
        let safe = min(currentIndex, watcher.pendingItems.count - 1)
        return watcher.pendingItems[safe]
    }

    private var askBatchCount: Int {
        watcher.pendingItems.filter { $0.policy == .ask }.count
    }

    private var canEditCurrent: Bool {
        guard let item = currentItem, item.request.ops.count == 1 else { return false }
        switch item.request.ops[0] {
        case .addClip: return true
        case .updateSection(_, _, let content, _): return content != nil
        default: return false
        }
    }

    var body: some View {
        Group {
            if let item = currentItem {
                VStack(alignment: .leading, spacing: BinderTheme.spacingMD) {
                    headerRow(item)
                    reasonRow(item)

                    if isEditing {
                        TextEditor(text: $editedText)
                            .font(BinderTheme.monoFont)
                            .frame(minHeight: 160, maxHeight: 220)
                            .padding(4)
                            .background(BinderTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
                    } else {
                        diffList(item)
                    }

                    noteAndTrustRow(item)
                    actionButtons(item)
                }
                .padding(BinderTheme.spacingLG)
                .frame(width: 460)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusLG))
                .overlay(
                    RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusLG)
                        .stroke(BinderTheme.surfaceBorder, lineWidth: 1)
                )
            } else {
                Color.clear
                    .frame(width: 1, height: 1)
                    .onAppear { onClose() }
            }
        }
        .onChange(of: watcher.pendingItems.count) { _, newCount in
            if newCount == 0 {
                onClose()
            } else if currentIndex >= newCount {
                currentIndex = max(0, newCount - 1)
            }
            resetDraftState()
        }
    }

    private func headerRow(_ item: PendingProposalItem) -> some View {
        HStack(spacing: BinderTheme.spacingSM) {
            Image(systemName: item.policy == .alwaysAsk ? "shield.lefthalf.filled" : "sparkles")
                .foregroundStyle(item.policy == .alwaysAsk ? BinderTheme.warningText : BinderTheme.accent)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.request.agent)
                        .font(BinderTheme.titleFont)
                    Text("→ \(item.request.project)")
                        .font(BinderTheme.captionFont)
                        .foregroundStyle(BinderTheme.textSecondary)
                }
                HStack(spacing: 6) {
                    Text(item.policy == .alwaysAsk ? "Always Ask" : "Ask")
                        .font(BinderTheme.captionFont.weight(.semibold))
                        .foregroundStyle(item.policy == .alwaysAsk ? BinderTheme.warningText : BinderTheme.accent)
                    Text("· +\(item.preview.totalAddedTokens) / −\(item.preview.totalRemovedTokens) tok")
                        .font(BinderTheme.badgeFont)
                        .foregroundStyle(BinderTheme.textSecondary)
                }
            }

            Spacer()

            if watcher.pendingItems.count > 1 {
                HStack(spacing: 4) {
                    Button {
                        currentIndex = max(0, currentIndex - 1)
                        resetDraftState()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.borderless)
                    .disabled(currentIndex == 0)

                    Text("\(min(currentIndex + 1, watcher.pendingItems.count))/\(watcher.pendingItems.count)")
                        .font(BinderTheme.badgeFont)
                        .foregroundStyle(BinderTheme.textSecondary)

                    Button {
                        currentIndex = min(watcher.pendingItems.count - 1, currentIndex + 1)
                        resetDraftState()
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.borderless)
                    .disabled(currentIndex >= watcher.pendingItems.count - 1)
                }
            }
        }
    }

    private func reasonRow(_ item: PendingProposalItem) -> some View {
        Text(item.request.reason)
            .font(BinderTheme.bodyFont)
            .foregroundStyle(BinderTheme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diffList(_ item: PendingProposalItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
                ForEach(item.preview.operations) { op in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(op.summary)
                                .font(BinderTheme.captionFont.weight(.semibold))
                            Spacer()
                            if op.addedTokens > 0 || op.removedTokens > 0 {
                                Text("+\(op.addedTokens) / −\(op.removedTokens)")
                                    .font(BinderTheme.badgeFont)
                                    .foregroundStyle(BinderTheme.textSecondary)
                            }
                        }

                        if !op.diffLines.isEmpty {
                            VStack(alignment: .leading, spacing: 1) {
                                ForEach(op.diffLines) { line in
                                    Text((line.kind == .added ? "+ " : (line.kind == .removed ? "− " : "  ")) + line.text)
                                        .font(BinderTheme.monoFont)
                                        .foregroundStyle(line.kind == .added ? Color.green : (line.kind == .removed ? Color.red : BinderTheme.textPrimary))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(
                                            line.kind == .added ? Color.green.opacity(0.10) :
                                            (line.kind == .removed ? Color.red.opacity(0.10) : Color.clear)
                                        )
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
                        }
                    }
                    .padding(BinderTheme.spacingSM)
                    .background(BinderTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
                }
            }
        }
        .frame(minHeight: 140, maxHeight: 220)
    }

    private func noteAndTrustRow(_ item: PendingProposalItem) -> some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingXS) {
            TextField("Optional note for \(item.request.agent)…", text: $reviewerNote)
                .textFieldStyle(.roundedBorder)
                .font(BinderTheme.bodyFont)

            if item.policy == .ask {
                Toggle("Trust \(item.request.agent) for this change for 1 hour", isOn: $trustForOneHour)
                    .font(BinderTheme.captionFont)
                    .controlSize(.small)
            }
        }
    }

    private func actionButtons(_ item: PendingProposalItem) -> some View {
        HStack(spacing: BinderTheme.spacingSM) {
            Button("Later") {
                watcher.deferProposal(id: item.id)
                resetDraftState()
            }
            .controlSize(.small)

            if canEditCurrent {
                Button(isEditing ? "Diff" : "Edit") {
                    if !isEditing {
                        loadEditableText(from: item)
                    }
                    isEditing.toggle()
                }
                .controlSize(.small)
            }

            Spacer()

            if askBatchCount > 1 && item.policy == .ask {
                Button("Approve All (\(askBatchCount))") {
                    watcher.approveAllAsk(note: reviewerNote)
                    resetDraftState()
                }
                .controlSize(.small)
            }

            Button("Reject") {
                watcher.reject(id: item.id, note: reviewerNote)
                resetDraftState()
            }
            .controlSize(.small)

            Button("Approve (⌘↩)") {
                let overrideOps = buildEditedOpsIfNeeded(for: item)
                watcher.approve(
                    id: item.id,
                    overrideOps: overrideOps,
                    note: reviewerNote,
                    trustForOneHour: trustForOneHour
                )
                resetDraftState()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .keyboardShortcut(.return, modifiers: .command)
        }
    }

    private func loadEditableText(from item: PendingProposalItem) {
        guard let op = item.request.ops.first else { return }
        switch op {
        case .addClip(let text, _, _):
            editedText = text
        case .updateSection(_, _, let content, _):
            editedText = content ?? ""
        default:
            editedText = ""
        }
    }

    private func buildEditedOpsIfNeeded(for item: PendingProposalItem) -> [ProposalOperation]? {
        guard isEditing, let op = item.request.ops.first else { return nil }
        switch op {
        case .addClip(_, let source, let note):
            return [.addClip(text: editedText, source: source, note: note)]
        case .updateSection(let section, let baseVersion, _, _):
            return [.updateSection(section: section, baseVersion: baseVersion, content: editedText, edits: nil)]
        default:
            return nil
        }
    }

    private func resetDraftState() {
        reviewerNote = ""
        trustForOneHour = false
        isEditing = false
        editedText = ""
    }
}
