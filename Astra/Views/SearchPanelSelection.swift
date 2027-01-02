import CoreGraphics
import Observation
import SwiftData

/// The row that Return opens. It stays on its row when the list changes around
/// it, and while nobody has chosen one it is the first.
struct SearchPanelSelection: Equatable {
    private var chosen: PersistentIdentifier?
    private var position = 0

    /// A row that left the list gives its place to the one that took it.
    func rowID(in rows: [PersistentIdentifier]) -> PersistentIdentifier? {
        index(in: rows).map { rows[$0] }
    }

    mutating func select(_ id: PersistentIdentifier, in rows: [PersistentIdentifier]) {
        guard let index = rows.firstIndex(of: id) else { return }
        chosen = id
        position = index
    }

    /// Stops at both ends.
    mutating func move(by offset: Int, in rows: [PersistentIdentifier]) {
        guard let current = index(in: rows) else { return }
        position = min(max(current + offset, 0), rows.count - 1)
        chosen = rows[position]
    }

    private func index(in rows: [PersistentIdentifier]) -> Int? {
        guard !rows.isEmpty else { return nil }
        guard let chosen else { return 0 }
        return rows.firstIndex(of: chosen) ?? min(position, rows.count - 1)
    }
}

/// Tells a pointer that moves from one that rests while the list moves under
/// it: both arrive as a hover over a row, and only the first one selects.
struct SearchPanelPointer: Equatable {
    private static let minimumDistance: CGFloat = 1
    private var rest: CGPoint?

    /// - Parameter location: in the window, which does not scroll.
    mutating func moves(to location: CGPoint) -> Bool {
        guard let rest else {
            self.rest = location
            return false
        }
        guard hypot(location.x - rest.x, location.y - rest.y) >= Self.minimumDistance else { return false }
        self.rest = location
        return true
    }

    /// The list is about to change under the pointer, so the next place it
    /// reports only says where it rests.
    mutating func forget() {
        rest = nil
    }
}

/// The selection of an open panel. A class, so that a key press draws the rows
/// again and does not search again.
@MainActor
@Observable
final class SearchPanelSelectionModel {
    private var selection = SearchPanelSelection()
    @ObservationIgnored private var pointer = SearchPanelPointer()

    func rowID(in list: SearchPanelList) -> PersistentIdentifier? {
        selection.rowID(in: list.rowIDs)
    }

    func move(by offset: Int, in list: SearchPanelList) {
        pointer.forget()
        selection.move(by: offset, in: list.rowIDs)
    }

    /// - Parameter row: nil for the parts of the list that nobody can select.
    ///   They count too: a row can scroll under a pointer that rests there.
    func pointerIsAt(_ location: CGPoint, over row: PersistentIdentifier?, in list: SearchPanelList) {
        guard pointer.moves(to: location), let row, row != rowID(in: list) else { return }
        selection.select(row, in: list.rowIDs)
    }

    /// Another search: back to the first row.
    func restart() {
        pointer.forget()
        selection = SearchPanelSelection()
    }
}
