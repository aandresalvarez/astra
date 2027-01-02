import SwiftUI
import ASTRAModels

/// The card under the pointer, while the person drags it.
///
/// `card` and `target` change a few times in a drag, and `translation` with
/// every movement. Only the preview reads `translation`, so a movement does not
/// run the columns again, however many cards they hold.
@MainActor
@Observable
final class KanbanPageDrag {
    struct Card {
        let task: AgentTask
        let category: KanbanCategory
        let frame: CGRect
        /// The columns that take this task.
        let destinations: [KanbanCategory]
        let canDelete: Bool
        var waitingText: String?
        var activity: TaskActivityPresentation?
        var wait: TaskPageWait?
    }

    private(set) var card: Card?
    private(set) var target: KanbanDropTarget?
    private(set) var translation: CGSize = .zero

    func begin(_ card: Card) {
        self.card = card
        target = nil
        translation = .zero
    }

    func move(to location: CGPoint, translation: CGSize, over geometry: KanbanDropGeometry) {
        guard let card else { return }
        self.translation = translation
        let target = Self.target(at: location, for: card, in: geometry)
        if self.target != target { self.target = target }
    }

    func end() {
        card = nil
        target = nil
        translation = .zero
    }

    /// The tray lies over the columns, so what it holds comes first.
    static func target(at location: CGPoint, for card: Card, in geometry: KanbanDropGeometry) -> KanbanDropTarget? {
        func contains(_ frame: CGRect?) -> Bool {
            guard let frame, !frame.isNull else { return false }
            return frame.insetBy(dx: -8, dy: -8).contains(location)
        }
        if card.canDelete, contains(geometry.utilityDropFrame) { return .discard }
        let category = card.destinations.first { contains(geometry.trayFrames[$0]) }
            ?? card.destinations.first { contains(geometry.columnFrames[$0]) }
        return category.map(KanbanDropTarget.category)
    }
}

/// The card that follows the pointer.
struct KanbanPageDragPreview: View {
    let drag: KanbanPageDrag
    let now: Date

    var body: some View {
        if let card = drag.card, card.task.isLive {
            KanbanPageCardView(
                task: card.task, category: card.category, now: now,
                waitingText: card.waitingText, activity: card.activity, wait: card.wait, isDragPreview: true
            )
                .frame(width: card.frame.width)
                .position(
                    x: card.frame.midX + drag.translation.width,
                    y: card.frame.midY + drag.translation.height
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Where a card can go that has no column on the page: the queue while nothing
/// is queued, and deletion. It shows only during a drag.
///
/// It keeps its place while it is invisible, so the columns do not move when a
/// drag starts and its frames are known before the pointer gets there.
struct KanbanPageDropTray: View {
    let drag: KanbanPageDrag
    /// The columns that are not on the page and can take a card.
    let categories: [KanbanCategory]
    let geometry: KanbanDropGeometry

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isShown: Bool {
        drag.card.map { $0.canDelete || !$0.destinations.isEmpty } ?? false
    }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(categories) { category in
                item(category.displayTitle, icon: "clock", isTarget: drag.target == .category(category), tint: Stanford.workspaceAccent)
                    .opacity(drag.card?.destinations.contains(category) == false ? 0.4 : 1)
                    .recordsKanbanFrame { geometry.trayFrames[category] = $0 }
                    .onDisappear { geometry.trayFrames[category] = nil }
            }
            item("Delete", icon: "trash", isTarget: drag.target == .discard, tint: Stanford.failed)
                .recordsKanbanFrame { geometry.utilityDropFrame = $0 }
        }
        .padding(8)
        .background(Stanford.cardBackground, in: RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
                .strokeBorder(Stanford.borderRest)
        }
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .padding(.bottom, 18)
        .opacity(isShown ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isShown)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func item(_ title: String, icon: String, isTarget: Bool, tint: Color) -> some View {
        Label(title, systemImage: icon)
            .font(Stanford.ui(13, weight: .medium))
            .foregroundStyle(isTarget ? tint : Stanford.textSecondary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(
                isTarget ? tint.opacity(0.12) : Color.primary.opacity(0.03),
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                    .strokeBorder(isTarget ? tint : Stanford.borderRest, style: StrokeStyle(lineWidth: 1, dash: isTarget ? [] : [3, 3]))
            }
    }
}

extension View {
    /// Not a preference: on macOS 15 one can keep the frame from before a short
    /// scroll, and a card is then dropped on the wrong column.
    func recordsKanbanFrame(_ record: @escaping (CGRect) -> Void) -> some View {
        onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(kanbanBoardCoordinateSpace))
        } action: { frame in
            record(frame)
        }
    }
}
