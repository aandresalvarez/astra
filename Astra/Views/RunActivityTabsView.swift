import SwiftUI

enum RunActivityLayout {
    static let disclosureMinimumHitHeight: CGFloat = 40
    static let disclosureIconHitFrame: CGFloat = 28
    static let tabMinimumHitHeight: CGFloat = 34
    static let progressMessageLineLimit = 4
    /// Longer than this, an update may not fit its collapsed lines, so it
    /// offers to show the rest.
    static let progressMessageExpandableLength = 240
}

struct RunActivityDetailSection<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: systemImage)
                .font(Stanford.chatMeta())
                .foregroundStyle(Stanford.textTertiary)
            content()
        }
        .padding(.vertical, 7)
    }
}

struct RunActivityTabStrip: View {
    let tabs: [RunActivityTabDescriptor]
    let selectedTab: RunActivityTab
    let onSelect: (RunActivityTab) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                ForEach(tabs) { descriptor in
                    tabButton(descriptor)
                }
                Spacer(minLength: 0)
            }

            AppMenu(name: "Run activity view", startsAtCurrent: true) {
                ForEach(tabs) { descriptor in
                    MenuChoice(
                        descriptor.accessibilityLabel, systemImage: descriptor.tab.systemImage,
                        isCurrent: descriptor.tab == selectedTab
                    ) { onSelect(descriptor.tab) }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: selectedTab.systemImage)
                        .font(Stanford.ui(11))
                    Text("View: \(selectedTab.title)")
                        .font(Stanford.chatSection())
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(Stanford.ui(9))
                }
                .foregroundStyle(Stanford.workspaceAccent)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: RunActivityLayout.tabMinimumHitHeight)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(.plain)
            .accessibilityLabel("Run activity view")
            .accessibilityValue(selectedTab.title)
        }
    }

    private func tabButton(_ descriptor: RunActivityTabDescriptor) -> some View {
        let isSelected = descriptor.tab == selectedTab
        return Button {
            onSelect(descriptor.tab)
        } label: {
            HStack(spacing: 5) {
                Text(descriptor.tab.title)
                    .font(Stanford.chatSection())
                if let count = descriptor.countText {
                    Text(count)
                        .font(Stanford.chatMeta(10))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Stanford.workspaceAccent : Stanford.textTertiary)
                }
            }
            .foregroundStyle(isSelected ? Stanford.workspaceAccent : Stanford.textSecondary)
            .padding(.horizontal, 10)
            .frame(minHeight: RunActivityLayout.tabMinimumHitHeight)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(isSelected ? Stanford.workspaceAccent : Color.clear)
                    .frame(height: 2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(descriptor.accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct RunActivitySelectedTabView<ToolsContent: View, PolicyContent: View, LogsContent: View>: View {
    let selectedTab: RunActivityTab
    let isRunning: Bool
    let presentation: RunActivityPresentation
    let planItems: [TaskProtocolTodoItem]
    let updateHistoryAnchorID: UUID?
    let onSelectUpdateHistoryAnchor: (UUID?) -> Void
    /// Nil where the page has no list of files to show.
    let onOpenFiles: (() -> Void)?
    private let toolsContent: () -> ToolsContent
    private let policyContent: () -> PolicyContent
    private let logsContent: () -> LogsContent

    init(
        selectedTab: RunActivityTab,
        isRunning: Bool,
        presentation: RunActivityPresentation,
        planItems: [TaskProtocolTodoItem],
        updateHistoryAnchorID: UUID?,
        onSelectUpdateHistoryAnchor: @escaping (UUID?) -> Void,
        onOpenFiles: (() -> Void)?,
        @ViewBuilder toolsContent: @escaping () -> ToolsContent,
        @ViewBuilder policyContent: @escaping () -> PolicyContent,
        @ViewBuilder logsContent: @escaping () -> LogsContent
    ) {
        self.selectedTab = selectedTab
        self.isRunning = isRunning
        self.presentation = presentation
        self.planItems = planItems
        self.updateHistoryAnchorID = updateHistoryAnchorID
        self.onSelectUpdateHistoryAnchor = onSelectUpdateHistoryAnchor
        self.onOpenFiles = onOpenFiles
        self.toolsContent = toolsContent
        self.policyContent = policyContent
        self.logsContent = logsContent
    }

    @ViewBuilder
    var body: some View {
        switch selectedTab {
        case .updates:
            RunActivityProgressTimelineView(
                presentation: RunActivityProgressTimelinePresentation(
                    messages: presentation.timeline,
                    planItems: planItems,
                    historyAnchorID: updateHistoryAnchorID
                ),
                operations: presentation.operations,
                isRunning: isRunning,
                onSelectHistoryAnchor: onSelectUpdateHistoryAnchor
            )
        case .tools:
            toolsContent()
        case .files:
            Button { onOpenFiles?() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(Stanford.ui(11))
                    Text("\(presentation.files.count) changed \(presentation.files.count == 1 ? "file" : "files")")
                        .font(Stanford.chatSection())
                    Spacer(minLength: 8)
                    if onOpenFiles != nil {
                        Image(systemName: "arrow.right")
                            .font(Stanford.ui(10))
                    }
                }
                .foregroundStyle(onOpenFiles == nil ? Stanford.textSecondary : Stanford.workspaceAccent)
                .frame(minHeight: RunActivityLayout.tabMinimumHitHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onOpenFiles == nil)
        case .policy:
            policyContent()
        case .logs:
            logsContent()
        }
    }
}

/// What the run is doing and what it has done, from its recorded operations:
/// one compact row above the timeline. While the run is going it refreshes
/// its ages on a timer, which changes what is displayed and nothing else.
struct RunActivityOperationsSummaryRow: View {
    let operations: RunOperationsPresentation

    var body: some View {
        if operations.isRunning {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                content(now: context.date)
            }
        } else {
            content(now: Date())
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let live = operations.runID.flatMap { RunLiveActivityStore.shared.activity(for: $0) }
        let lines = [
            operations.currentActivityLine(now: now),
            operations.summaryLine,
            operations.freshnessLine(now: now, live: live)
        ].compactMap { $0 }
        if !lines.isEmpty {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: operations.isRunning ? "waveform.path.ecg" : "list.bullet.rectangle")
                    .font(Stanford.ui(11))
                    .foregroundStyle(Stanford.textTertiary)
                    .frame(width: 14, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(index == 0 ? Stanford.chatSection() : Stanford.chatMeta())
                            .foregroundStyle(index == 0 ? Stanford.textSecondary : Stanford.textTertiary)
                            .lineLimit(2)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 7)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Observed activity: \(lines.joined(separator: ". "))")
        }
    }
}

struct RunActivityProgressTimelineView: View {
    let presentation: RunActivityProgressTimelinePresentation
    var operations: RunOperationsPresentation = .empty
    let isRunning: Bool
    let onSelectHistoryAnchor: (UUID?) -> Void
    /// Updates the user opened: shown whole, as markdown, until closed again.
    @State private var expandedMessageIDs: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RunActivityOperationsSummaryRow(operations: operations)
            if presentation.phases.isEmpty {
                messageTimeline(presentation.visibleMessages)
            } else {
                phaseTimeline
            }

            historyControls
        }
    }

    private var phaseTimeline: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(presentation.phases) { phase in
                phaseRow(phase)
                if phase.id == presentation.messageAttachmentPhaseID {
                    if presentation.visibleMessages.isEmpty {
                        if phase.status == .active, isRunning {
                            Text("Waiting for the next progress update…")
                                .font(Stanford.chatMeta())
                                .foregroundStyle(Stanford.textTertiary)
                                .padding(.leading, 34)
                                .padding(.bottom, 8)
                        }
                    } else {
                        messageTimeline(presentation.visibleMessages)
                            .padding(.leading, 18)
                    }
                }
            }
        }
    }

    private func phaseRow(_ phase: RunActivityProgressPhasePresentation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: phaseIcon(phase.status))
                .font(Stanford.ui(14))
                .foregroundStyle(phaseColor(phase.status))
                .frame(width: 18, height: 20)
            Text(phase.title)
                .font(Stanford.chatSection(13))
                .foregroundStyle(phase.status == .active ? Stanford.workspaceAccent : Stanford.readingText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Text(phaseStatusLabel(phase.status))
                .font(Stanford.chatMeta())
                .foregroundStyle(phaseColor(phase.status))
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private func messageTimeline(_ messages: [TaskRunProgressMessage]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                let isCurrent = isRunning && message.id == messages.last?.id
                HStack(alignment: .top, spacing: 9) {
                    VStack(spacing: 0) {
                        Image(systemName: timelineIcon(message, isCurrent: isCurrent))
                            .font(Stanford.ui(message.origin == .agent ? (isCurrent ? 12 : 7) : 10))
                            .foregroundStyle(timelineColor(message, isCurrent: isCurrent))
                            .frame(width: 14, height: 16)
                            .accessibilityLabel(message.origin == .agent ? "Agent update" : "Observed activity")
                        if index < messages.count - 1 {
                            Rectangle()
                                .fill(Stanford.separator)
                                .frame(width: 1)
                                .frame(minHeight: 28)
                        }
                    }

                    Text(message.timestamp.formatted(date: .omitted, time: .shortened))
                        .font(Stanford.chatMeta())
                        .foregroundStyle(Stanford.textTertiary)
                        .monospacedDigit()
                        .frame(width: 58, alignment: .leading)

                    progressMessageBody(message, isCurrent: isCurrent)
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 7)
                .background(isCurrent ? Stanford.workspaceAccent.opacity(0.055) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous))
            }
        }
    }

    /// An agent's message is a dot; what was observed in the run's operations
    /// has its own mark, so the two are never mistaken for each other.
    private func timelineIcon(_ message: TaskRunProgressMessage, isCurrent: Bool) -> String {
        switch message.origin {
        case .agent: isCurrent ? "circle.inset.filled" : "circle.fill"
        case .observed: "gearshape"
        case .observedFailure: "exclamationmark.triangle"
        }
    }

    private func timelineColor(_ message: TaskRunProgressMessage, isCurrent: Bool) -> Color {
        if message.origin == .observedFailure { return Stanford.poppy }
        return isCurrent ? Stanford.workspaceAccent : Stanford.textTertiary
    }

    /// An update is clamped to a few lines; a long one can be opened in place
    /// to read it whole, rendered as markdown, and closed again.
    @ViewBuilder
    private func progressMessageBody(_ message: TaskRunProgressMessage, isCurrent: Bool) -> some View {
        let isExpanded = expandedMessageIDs.contains(message.id)
        let isExpandable = message.text.count > RunActivityLayout.progressMessageExpandableLength
            || message.text.filter { $0 == "\n" }.count >= RunActivityLayout.progressMessageLineLimit
        VStack(alignment: .leading, spacing: 4) {
            if isExpanded {
                MarkdownTextView(text: message.text, isSelectable: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(message.text)
                    .font(Stanford.chatSection())
                    .foregroundStyle(isCurrent ? Stanford.readingText : Stanford.textSecondary)
                    .lineLimit(RunActivityLayout.progressMessageLineLimit)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if isExpandable {
                Button(isExpanded ? "Show less" : "Show full update") {
                    if isExpanded {
                        expandedMessageIDs.remove(message.id)
                    } else {
                        expandedMessageIDs.insert(message.id)
                    }
                }
                .font(Stanford.chatMeta(12))
                .buttonStyle(.plain)
                .foregroundStyle(Stanford.workspaceAccent)
                .accessibilityHint(isExpanded ? "Collapses this update" : "Shows this update in full")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var historyControls: some View {
        if presentation.isBrowsingHistory {
            HStack(spacing: 14) {
                if let olderAnchorID = presentation.olderPageAnchorID {
                    historyButton(
                        "Older (\(presentation.olderMessageCount))",
                        systemImage: "chevron.left",
                        anchorID: olderAnchorID
                    )
                }
                if let newerAnchorID = presentation.newerPageAnchorID {
                    historyButton(
                        "Newer (\(presentation.newerMessageCount))",
                        systemImage: "chevron.right",
                        anchorID: newerAnchorID
                    )
                }
                Button("Recent only") {
                    onSelectHistoryAnchor(nil)
                }
                .font(Stanford.chatMeta(12))
                .buttonStyle(.plain)
                .foregroundStyle(Stanford.workspaceAccent)
            }
            .padding(.vertical, 7)
        } else if presentation.totalMessageCount > RunActivityProgressTimelinePresentation.compactMessageLimit,
                  let latestAnchorID = presentation.latestPageAnchorID {
            historyButton(
                "Browse all (\(presentation.totalMessageCount))",
                systemImage: "chevron.right",
                anchorID: latestAnchorID
            )
            .padding(.vertical, 7)
        }
    }

    private func historyButton(_ title: String, systemImage: String, anchorID: UUID) -> some View {
        Button {
            onSelectHistoryAnchor(anchorID)
        } label: {
            Label(title, systemImage: systemImage)
                .font(Stanford.chatMeta(12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Stanford.workspaceAccent)
    }

    private func phaseIcon(_ status: RunActivityProgressPhaseStatus) -> String {
        switch status {
        case .completed: "checkmark.circle.fill"
        case .active: "circle.inset.filled"
        case .upcoming: "circle"
        }
    }

    private func phaseColor(_ status: RunActivityProgressPhaseStatus) -> Color {
        switch status {
        case .completed: Stanford.paloAltoGreen
        case .active: Stanford.workspaceAccent
        case .upcoming: Stanford.textTertiary
        }
    }

    private func phaseStatusLabel(_ status: RunActivityProgressPhaseStatus) -> String {
        switch status {
        case .completed: "Complete"
        case .active: "Current"
        case .upcoming: "Queued"
        }
    }
}
