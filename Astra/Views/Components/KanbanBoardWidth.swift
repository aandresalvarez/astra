import SwiftUI

/// How wide a column is when the board fills its page.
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
        density: KanbanBoardDensity,
        pageWidth: CGFloat
    ) -> CGFloat {
        let usual = density.columnWidth(for: category)
        guard let index = columns.firstIndex(of: category) else { return usual }
        let spacing = KanbanBoardLayout.columnSpacing * CGFloat(columns.count - 1)
        let available = pageWidth.rounded(.down) - rowInset * 2 - spacing
        let total = columns.reduce(0) { $0 + density.columnWidth(for: $1) }
        guard available > total else { return usual }
        let before = columns[..<index].reduce(0) { $0 + density.columnWidth(for: $1) }
        let leading = (available * before / total).rounded(.down)
        let trailing = (available * (before + usual) / total).rounded(.down)
        return trailing - leading
    }
}

extension View {
    /// `columns` are all the columns of a board that fills its page; `nil` is a
    /// board of the usual width.
    ///
    /// The width comes from the scroll view around the columns during layout.
    /// Measuring it into view state would show the usual widths first and then
    /// jump.
    @ViewBuilder
    func kanbanColumnWidth(
        _ category: KanbanCategory,
        among columns: [KanbanCategory]?,
        density: KanbanBoardDensity
    ) -> some View {
        if let columns {
            containerRelativeFrame(.horizontal) { pageWidth, _ in
                KanbanBoardWidth.width(of: category, among: columns, density: density, pageWidth: pageWidth)
            }
        } else {
            frame(width: density.columnWidth(for: category))
        }
    }
}
