import SwiftUI

/// How wide a column is on the page of the board.
enum KanbanBoardWidth {
    /// What the board leaves free at each side of the row of columns.
    static let rowInset: CGFloat = 2

    /// The columns share the page in proportion to their usual widths, so
    /// Review stays the widest. On a page too narrow for all of them each one
    /// keeps its usual width, and the row scrolls.
    ///
    /// Each edge is rounded, and not each width: the columns then end exactly
    /// where the page does.
    static func width(
        of category: KanbanCategory,
        among columns: [KanbanCategory],
        pageWidth: CGFloat
    ) -> CGFloat {
        let usual = KanbanBoardLayout.columnWidth(for: category)
        guard let index = columns.firstIndex(of: category) else { return usual }
        let spacing = KanbanBoardLayout.columnSpacing * CGFloat(columns.count - 1)
        let available = pageWidth.rounded(.down) - rowInset * 2 - spacing
        let total = columns.reduce(0) { $0 + KanbanBoardLayout.columnWidth(for: $1) }
        guard available > total else { return usual }
        let before = columns[..<index].reduce(0) { $0 + KanbanBoardLayout.columnWidth(for: $1) }
        let leading = (available * before / total).rounded(.down)
        let trailing = (available * (before + usual) / total).rounded(.down)
        return trailing - leading
    }
}

extension View {
    /// `columns` are all the columns of the board.
    ///
    /// The width comes from the scroll view around the columns during layout.
    /// Measuring it into view state would show the usual widths first and then
    /// jump.
    func kanbanColumnWidth(_ category: KanbanCategory, among columns: [KanbanCategory]) -> some View {
        containerRelativeFrame(.horizontal) { pageWidth, _ in
            KanbanBoardWidth.width(of: category, among: columns, pageWidth: pageWidth)
        }
    }
}
