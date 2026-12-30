import CoreGraphics
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Search panel selection")
@MainActor
struct SearchPanelSelectionTests {
    private let tasks = (0..<5).map { AgentTask(title: "Task \($0)", goal: "") }
    private var ids: [PersistentIdentifier] { tasks.map(\.persistentModelID) }

    private func list(_ tasks: [AgentTask]) -> SearchPanelList {
        SearchPanelList(searchText: "", sections: [.init(group: .recent, rows: tasks.map(SearchPanelRow.init))])
    }

    @Test("Nobody chose a row: it is the first one, also when another one becomes the first")
    func startsAtTheFirst() {
        let selection = SearchPanelSelection()
        #expect(selection.rowID(in: ids) == ids[0])
        #expect(selection.rowID(in: ids.reversed()) == ids[4])
        #expect(selection.rowID(in: []) == nil)
    }

    @Test("It moves row by row and stops at both ends")
    func movesAndStops() {
        var selection = SearchPanelSelection()
        selection.move(by: -1, in: ids)
        #expect(selection.rowID(in: ids) == ids[0])
        selection.move(by: 1, in: ids)
        #expect(selection.rowID(in: ids) == ids[1])
        for _ in 0..<9 { selection.move(by: 1, in: ids) }
        #expect(selection.rowID(in: ids) == ids[4])
        selection.move(by: 1, in: [])
        #expect(selection.rowID(in: ids) == ids[4])
    }

    @Test("It stays on its row when the list changes order")
    func followsItsRow() {
        var selection = SearchPanelSelection()
        selection.move(by: 1, in: ids)
        #expect(selection.rowID(in: ids.reversed()) == ids[1])
    }

    @Test("A row that leaves gives its place to the next one, and the last row to the one before it")
    func listShrinks() {
        var selection = SearchPanelSelection()
        selection.select(ids[2], in: ids)
        #expect(selection.rowID(in: ids.filter { $0 != ids[2] }) == ids[3])
        #expect(selection.rowID(in: Array(ids.prefix(1))) == ids[0])
        // The arrows go on from the place it shows.
        selection.move(by: 1, in: ids.filter { $0 != ids[2] })
        #expect(selection.rowID(in: ids) == ids[4])
    }

    @Test("Only a pointer that moves selects")
    func pointer() {
        let list = list(tasks)
        let model = SearchPanelSelectionModel()
        let rest = CGPoint(x: 200, y: 300)

        // It rests where the panel opens.
        model.pointerIsAt(rest, over: ids[3], in: list)
        #expect(model.rowID(in: list) == ids[0])
        // The list scrolls under it.
        model.pointerIsAt(rest, over: ids[4], in: list)
        #expect(model.rowID(in: list) == ids[0])
        // The person moves it.
        model.pointerIsAt(CGPoint(x: 203, y: 300), over: ids[4], in: list)
        #expect(model.rowID(in: list) == ids[4])
    }

    @Test("After an arrow key or another search, the pointer has to move again")
    func pointerAfterKeys() {
        let list = list(tasks)
        let model = SearchPanelSelectionModel()
        model.pointerIsAt(.zero, over: ids[1], in: list)
        model.pointerIsAt(CGPoint(x: 9, y: 0), over: ids[1], in: list)
        #expect(model.rowID(in: list) == ids[1])

        model.move(by: 1, in: list)
        model.pointerIsAt(CGPoint(x: 30, y: 40), over: ids[4], in: list)
        #expect(model.rowID(in: list) == ids[2])

        model.restart()
        model.pointerIsAt(CGPoint(x: 60, y: 80), over: ids[3], in: list)
        #expect(model.rowID(in: list) == ids[0])
        model.pointerIsAt(CGPoint(x: 64, y: 80), over: ids[3], in: list)
        #expect(model.rowID(in: list) == ids[3])
    }

    @Test("A pointer that stopped on a heading selects nothing when a row scrolls under it")
    func pointerOnAHeading() {
        let list = list(tasks)
        let model = SearchPanelSelectionModel()
        model.pointerIsAt(.zero, over: ids[1], in: list)
        model.pointerIsAt(CGPoint(x: 0, y: 50), over: nil, in: list)
        model.pointerIsAt(CGPoint(x: 0, y: 50), over: ids[3], in: list)
        #expect(model.rowID(in: list) == ids[0])
    }
}
