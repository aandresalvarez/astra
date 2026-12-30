import SwiftUI
import ASTRAModels
import ASTRACore

// MARK: - Kanban Task Card

struct KanbanTaskCardView: View {
    let task: AgentTask
    let category: KanbanCategory
    let density: KanbanBoardDensity
    let showDetails: Bool
    var isDragPreview = false
    @State private var isHovered = false

    private var threadMessageLabel: String {
        // Keep Kanban card layout independent from the live TaskEvent
        // relationship. SwiftUI can render many cards during layout, and
        // materializing event faults here has crashed production SwiftData.
        Self.threadMessageLabel(for: KanbanBoardPresentation.cardThreadMessageFallbackCount(goal: task.goal))
    }

    static func threadMessageLabel(for count: Int) -> String {
        count == 1 ? "1 message" : "\(count) messages"
    }

    /// Outcome metadata for the Review / Closed lanes. The visual signal is the
    /// card's leading accent bar; this label remains available for VoiceOver.
    private struct OutcomeState {
        let label: String
        let color: Color
    }

    private var outcomeState: OutcomeState? {
        guard let label = Self.outcomeLabel(for: task.status) else { return nil }

        switch task.status {
        case .pendingUser:
            return OutcomeState(
                label: label,
                color: Stanford.pendingUser
            )
        case .completed:
            return OutcomeState(
                label: label,
                color: Stanford.completed
            )
        case .failed:
            return OutcomeState(
                label: label,
                color: Stanford.failed
            )
        case .cancelled:
            return OutcomeState(
                label: label,
                color: Stanford.cancelled
            )
        case .budgetExceeded:
            return OutcomeState(
                label: label,
                color: Stanford.failed
            )
        case .draft, .queued, .running:
            return nil
        }
    }

    private var showsOutcomeAccent: Bool {
        (category == .review || category == .done) && outcomeState != nil
    }

    /// Colour for the left accent bar on Review cards — the outcome colour
    /// when we know the terminal state, the column colour otherwise. The
    /// small slab of colour lets you spot a red/amber card in the lane
    /// without parsing the chip text.
    private var accentBarColor: Color {
        if category == .review, let state = outcomeState {
            return state.color
        }
        return category.color
    }

    private var titleBadge: String? {
        task.title
            .split(whereSeparator: \.isWhitespace)
            .lazy
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) }
            .first { token in
                token.contains("-")
                    && token.contains(where: \.isNumber)
                    && token.contains(where: \.isLetter)
                    && token == token.uppercased()
            }
    }

    private var displayTitle: String {
        Self.displayTitle(for: task.title, titleBadge: titleBadge)
    }

    static func displayTitle(for title: String, titleBadge: String? = nil) -> String {
        let base: String
        if let titleBadge, let badgeRange = title.range(of: titleBadge) {
            var stripped = title
            stripped.removeSubrange(badgeRange)
            base = stripped.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        } else {
            base = title
        }
        return Self.shortenIdentifierTokens(Self.deduplicatedRepeatedTitle(base))
    }

    static func deduplicatedRepeatedTitle(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count.isMultiple(of: 2), !trimmed.isEmpty else { return trimmed }

        let midpoint = trimmed.index(trimmed.startIndex, offsetBy: trimmed.count / 2)
        let firstHalf = String(trimmed[..<midpoint])
        let secondHalf = String(trimmed[midpoint...])

        guard firstHalf == secondHalf else { return trimmed }
        return firstHalf.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var metadataLine: String? {
        let parts = Self.metadataParts(
            titleBadge: titleBadge,
            showDetails: showDetails,
            category: category,
            status: task.status,
            threadMessageLabel: threadMessageLabel,
            relativeUpdatedAt: Formatters.relativeShort(task.updatedAt)
        )
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// Middle-ellipsize identifier-like tokens (long, contain `. _ - /`) so
    /// the recognizable head and tail of the ID stay visible even when the
    /// title gets line-clipped. Normal prose is left alone (M5 in the review).
    static func shortenIdentifierTokens(
        _ text: String,
        maxTokenLength: Int = 28,
        keepEachSide: Int = 10
    ) -> String {
        Formatters.shortenIdentifierTokens(
            text,
            maxTokenLength: maxTokenLength,
            keepEachSide: keepEachSide
        )
    }

    static func outcomeLabel(for status: TaskStatus) -> String? {
        switch status {
        case .pendingUser:
            return "Needs input"
        case .completed:
            return "Run finished"
        case .failed:
            return "Run failed"
        case .cancelled:
            return "Cancelled"
        case .budgetExceeded:
            return "Budget hit"
        case .draft, .queued, .running:
            return nil
        }
    }

    static func metadataParts(
        titleBadge: String?,
        showDetails: Bool,
        category: KanbanCategory,
        status: TaskStatus,
        threadMessageLabel: String,
        relativeUpdatedAt: String
    ) -> [String] {
        var parts: [String] = []
        if (category == .review || category == .done), let outcome = outcomeLabel(for: status) {
            parts.append(outcome)
        }
        if let titleBadge {
            parts.append(titleBadge)
        }
        if showDetails {
            parts.append(threadMessageLabel)
        }
        if showDetails || category == .review || category == .done {
            parts.append(relativeUpdatedAt)
        }
        return parts
    }

    @ViewBuilder
    private var cardSurface: some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)

        if isDragPreview {
            shape
                .fill(Color.primary.opacity(0.04))
                .overlay {
                    shape.stroke(Stanford.borderRest, lineWidth: 1)
                }
        } else {
            shape
                .fill(Color.primary.opacity(
                    isHovered
                        ? KanbanBoardPresentation.cardHoverFillOpacity
                        : KanbanBoardPresentation.cardBaseFillOpacity
                ))
                .overlay {
                    shape.stroke(
                        Color.primary.opacity(
                            isHovered
                                ? KanbanBoardPresentation.cardHoverStrokeOpacity
                                : KanbanBoardPresentation.cardStrokeOpacity
                        ),
                        lineWidth: 1
                    )
                }
        }
    }

    var body: some View {
        let metadata = metadataLine
        VStack(alignment: .leading, spacing: metadata == nil ? 0 : 6) {
            Text(displayTitle)
                .font(Stanford.body(titleFontSize).weight(category == .done ? .medium : .semibold))
                .foregroundStyle(category == .done ? .secondary : .primary)
                .lineLimit(density.titleLineLimit)
                .fixedSize(horizontal: false, vertical: true)

            if let metadata {
                Text(metadata)
                    .font(Stanford.caption(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(Formatters.fullDate(task.updatedAt))
            }
        }
        .padding(density.cardPadding)
        .padding(.leading, category == .review ? 8 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface)
        .overlay(alignment: .leading) {
            // Left accent bar. On Review cards we use the per-outcome
            // colour (amber/green/red/grey) so the kind of attention
            // needed reads before you even look at the chip text.
            // Running cards get the same bar in lagunita with a slow
            // pulse — visible "this is alive" without a heavy spinner.
            if category == .review {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accentBarColor)
                    .frame(width: 3)
                    .opacity(0.85)
            } else if task.status == .running {
                RunningPulseBar()
            }
        }
        // Closed cards are archived — drop contrast so they recede visually
        // and a glance at the board clearly distinguishes "active work" from
        // "already filed."
        .opacity(category == .done && !isDragPreview ? 0.72 : 1)
        .scaleEffect(isDragPreview ? 1.035 : 1)
        .shadow(color: Color.black.opacity(isDragPreview ? 0.22 : 0), radius: isDragPreview ? 22 : 0, x: 0, y: isDragPreview ? 14 : 0)
        .compositingGroup()
        .contentShape(Rectangle())
        .onHover { hovering in
            guard !isDragPreview else { return }
            isHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint("Double-tap to open. Drag to move between columns.")
        .accessibilityAddTraits(.isButton)
    }

    /// Card title size per lane. Review gets a slight bump (the column is
    /// wider and typically holds output worth reading); Closed is smaller to
    /// reinforce that those cards are archived.
    private var titleFontSize: CGFloat {
        switch category {
        case .review: return 14
        case .done: return 13
        default: return 14
        }
    }

    /// Screen-reader-friendly summary for the whole card. Combines category,
    /// outcome (when present), badge identifier, and the task title so the
    /// status is not encoded only by colour / column position.
    private var accessibilityLabelText: String {
        var parts: [String] = ["\(category.displayTitle) task"]
        if let state = outcomeState, showsOutcomeAccent {
            parts.append(state.label)
        }
        if let badge = titleBadge {
            parts.append("identifier \(badge)")
        }
        parts.append(displayTitle)
        return parts.joined(separator: ", ")
    }
}

/// Slow-pulsing 3pt vertical bar shown on the leading edge of cards
/// whose task is `.running`. Reads as "this is alive" without the heavy
/// chrome of a spinner — keeps the card surface calm while still
/// signalling activity at a glance.
///
/// Animation is plain SwiftUI (no `TimelineView`) — `easeInOut` between
/// 0.35 and 1.0 opacity on a 1-second loop with autoreverse. Cheap, no
/// state machine, stops when the view leaves the hierarchy.
private struct RunningPulseBar: View {
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Stanford.running)
            .frame(width: 3)
            .opacity(reduceMotion ? 0.7 : (pulse ? 1.0 : 0.35))
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 1.0).repeatForever(autoreverses: true),
                value: pulse
            )
            .onAppear { if !reduceMotion { pulse = true } }
            .accessibilityHidden(true)
    }
}
