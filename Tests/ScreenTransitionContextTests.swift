import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Screen transition context")
@MainActor
struct ScreenTransitionContextTests {
    @Test("A shelf that opens says what was there before", arguments: [WorkspaceCanvasItem.markdown, .browser])
    func shelfOpens(item: WorkspaceCanvasItem) {
        let alone = ScreenTransitionPanelChange.beforeCanvasChange(
            current: nil, detailsShown: false, next: item, hasWorkspace: true
        )
        #expect(alone.fields == ["direction": "open", "panel_before": "none", "panel_after": "shelf_\(item.rawValue)"])

        let besideDetails = ScreenTransitionPanelChange.beforeCanvasChange(
            current: nil, detailsShown: true, next: item, hasWorkspace: true
        )
        #expect(besideDetails.fields == [
            "direction": "switch", "panel_before": "task_details", "panel_after": "shelf_\(item.rawValue)"
        ])
    }

    @Test("A shelf that closes is a close, or goes back to the details under it")
    func shelfCloses() {
        func close(detailsShown: Bool) -> [String: String] {
            ScreenTransitionPanelChange.beforeCanvasChange(
                current: .appPreview, detailsShown: detailsShown, next: nil, hasWorkspace: true
            ).fields
        }
        #expect(close(detailsShown: false)["direction"] == "close")
        #expect(close(detailsShown: false)["panel_after"] == "none")
        #expect(close(detailsShown: true)["direction"] == "switch")
        #expect(close(detailsShown: true)["panel_after"] == "task_details")
    }

    @Test("Another task while the details stay is not a panel close, and without a workspace there are none")
    func unchangedDetails() {
        let panel = ScreenTransitionPanelChange.panelName(canvas: nil, detailsShown: true, hasWorkspace: true)
        let transition = ScreenTransitionPanelChange(previous: panel, next: panel)
        #expect(transition.fields["direction"] == "none")
        #expect(transition.fields["panel_after"] == "task_details")
        #expect(ScreenTransitionPanelChange.panelName(canvas: nil, detailsShown: true, hasWorkspace: false) == nil)
    }

    @Test("Transition sizes count only the selected persistent owner")
    func ownerScopedCounts() throws {
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let original = AgentTask(title: "Original", goal: "Original")
        let copy = AgentTask(title: "Imported", goal: "Imported")
        copy.id = original.id
        context.insert(original); context.insert(copy)
        for _ in 0..<2 { context.insert(TaskRun(task: original)) }
        for _ in 0..<7 { context.insert(TaskRun(task: copy)) }
        try context.save()
        #expect(ScreenTransitionTaskFacts.fields(task: original, in: context)["run_count"] == "2")
        #expect(ScreenTransitionTaskFacts.fields(task: copy, in: context)["run_count"] == "7")
        #expect(ScreenTransitionTaskFacts.fields(task: nil, in: context).isEmpty)
    }
}
