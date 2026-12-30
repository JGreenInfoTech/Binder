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

        let width: CGFloat = 490
        let screen = NSScreen.main ?? NSScreen.screens.first
        let maxPanelHeight = min(680, max(500, (screen?.visibleFrame.height ?? 760) - 40))
        let panel = FloatingCapturePanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 520))
        panel.onEscape = { [weak self] in self?.close() }

        let view = ReviewPanelView(
            watcher: watcher,
            onClose: { [weak self] in self?.close() }
        )
        let hosting = NSHostingView(rootView: view)
        let fitted = hosting.fittingSize
        let resolvedHeight = min(max(fitted.height, 420), maxPanelHeight)
        panel.setContentSize(NSSize(width: width, height: resolvedHeight))
        panel.contentView = hosting

        positionTopRight(panel, width: width, height: panel.frame.height)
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
    @State private var expandedOps: Set<Int> = []

    private let collapsedLineLimit = 25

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
        case .updateSection(_, _, let content, _, _, _, _, _): return content != nil
        default: return false
        }
    }

    var body: some View {
        Group {
            if let item = currentItem {
                VStack(alignment: .leading, spacing: BinderTheme.spacingMD) {
                    headerRow(item)
                    reasonRow(item)
                    if !item.preview.secretFindings.isEmpty {
                        secretWarningBanner(item.preview.secretFindings)
                    }
                    if !item.preview.blockingDueItems.isEmpty || item.request.allowOverdueWrite {
                        overdueWriteWarningBanner(item.preview.blockingDueItems, isExplicitOverride: item.request.allowOverdueWrite)
                    }

                    if isEditing {
                        TextEditor(text: $editedText)
                            .font(BinderTheme.monoFont)
                            .frame(minHeight: 180, maxHeight: 260)
                            .padding(4)
                            .background(BinderTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
                    } else {
                        diffList(item)
                    }

                    noteAndTrustRow(item)
                    actionButtons(item)
                }
                .padding(BinderTheme.spacingLG)
                .frame(width: 490)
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

    private func secretWarningBanner(_ findings: [SecretFinding]) -> some View {
        let kinds = Array(Set(findings.map(\.kind))).sorted().joined(separator: ", ")
        return HStack(alignment: .top, spacing: BinderTheme.spacingSM) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(BinderTheme.warningText)
            Text("Potential secret detected (\(kinds)). Verify or redact before approving.")
                .font(BinderTheme.captionFont.weight(.medium))
                .foregroundStyle(BinderTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(BinderTheme.spacingSM)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BinderTheme.warningBackground, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
    }

    private func overdueWriteWarningBanner(_ blocking: [DueReminderItem], isExplicitOverride: Bool) -> some View {
        let headingText: String
        if blocking.isEmpty {
            headingText = "Overdue write override (allow_overdue_write: true) — escalated to Always Ask."
        } else if isExplicitOverride {
            headingText = "Overdue write override (allow_overdue_write: true) — leaves \(blocking.count) due/overdue deadline(s) unresolved:"
        } else {
            headingText = "Active deadline lock — escalated to Always Ask (leaves \(blocking.count) due/overdue deadline(s) unresolved):"
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: BinderTheme.spacingSM) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(BinderTheme.dangerText)
                Text(headingText)
                    .font(BinderTheme.captionFont.weight(.semibold))
                    .foregroundStyle(BinderTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(blocking.prefix(3).enumerated()), id: \.offset) { _, due in
                let status = due.isOverdue ? "OVERDUE \(due.dueDate)" : "DUE TODAY \(due.dueDate)"
                Text("• [\(status)] \(due.sectionSlug):L\(due.lineNumber) — \(due.summary)")
                    .font(BinderTheme.captionFont)
                    .foregroundStyle(BinderTheme.textPrimary)
                    .lineLimit(2)
            }
            if blocking.count > 3 {
                Text("• +\(blocking.count - 3) more blocking due item(s)")
                    .font(BinderTheme.captionFont)
                    .foregroundStyle(BinderTheme.textSecondary)
            }
        }
        .padding(BinderTheme.spacingSM)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BinderTheme.dangerBackground, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
        .overlay(
            RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM)
                .stroke(BinderTheme.dangerBorder, lineWidth: 1)
        )
    }

    private func diffList(_ item: PendingProposalItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BinderTheme.spacingSM) {
                ForEach(item.preview.operations) { op in
                    let isExpanded = expandedOps.contains(op.id)
                    let totalLines = op.diffLines.count
                    let visibleLines = isExpanded ? op.diffLines : Array(op.diffLines.prefix(collapsedLineLimit))
                    let hiddenCount = max(0, totalLines - visibleLines.count)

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

                        if !visibleLines.isEmpty {
                            VStack(alignment: .leading, spacing: 1) {
                                ForEach(visibleLines) { line in
                                    Text(diffPrefix(line.kind) + line.text)
                                        .font(BinderTheme.monoFont)
                                        .foregroundStyle(diffTextColor(line.kind))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(diffBackground(line.kind))
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))

                            if hiddenCount > 0 {
                                Button("Show full diff (+\(hiddenCount) more lines)") {
                                    expandedOps.insert(op.id)
                                }
                                .buttonStyle(.link)
                                .font(BinderTheme.captionFont)
                            } else if isExpanded && totalLines > collapsedLineLimit {
                                Button("Collapse diff") {
                                    expandedOps.remove(op.id)
                                }
                                .buttonStyle(.link)
                                .font(BinderTheme.captionFont)
                            }
                        }
                    }
                    .padding(BinderTheme.spacingSM)
                    .background(BinderTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: BinderTheme.cornerRadiusSM))
                }
            }
        }
        .frame(minHeight: 120, maxHeight: 250)
    }

    private func diffPrefix(_ kind: DiffLine.Kind) -> String {
        switch kind {
        case .added: return "+ "
        case .removed: return "− "
        case .context: return "  "
        case .separator: return "  "
        }
    }

    private func diffTextColor(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: return .green
        case .removed: return .red
        case .context: return BinderTheme.textSecondary
        case .separator: return BinderTheme.textSecondary.opacity(0.6)
        }
    }

    private func diffBackground(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: return Color.green.opacity(0.10)
        case .removed: return Color.red.opacity(0.10)
        case .context, .separator: return .clear
        }
    }

    private func noteAndTrustRow(_ item: PendingProposalItem) -> some View {
        VStack(alignment: .leading, spacing: BinderTheme.spacingXS) {
            TextField("Optional note for \(item.request.agent)…", text: $reviewerNote)
                .textFieldStyle(.roundedBorder)
                .font(BinderTheme.bodyFont)

            if item.policy == .ask {
                let opsLabel = Array(Set(item.request.ops.map(\.opName))).sorted().joined(separator: ", ")
                Toggle("Trust \(item.request.agent) for \(opsLabel) in \(item.request.project) for 1 hour", isOn: $trustForOneHour)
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
        case .updateSection(_, _, let content, _, _, _, _, _):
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
        case .updateSection(let section, let baseVersion, _, _, _, _, _, _):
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
        expandedOps.removeAll()
    }
}
