import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

@Suite("Archived workspaces in Shortcuts and Siri")
struct AstraWorkspaceIntentRulesTests {
    private func workspace(_ name: String, isArchived: Bool = false) -> AstraWorkspaceIntentRecord {
        AstraWorkspaceIntentRecord(
            id: UUID(), name: name, primaryPath: "/tmp/\(name)", icon: "folder", isArchived: isArchived
        )
    }

    private func task(_ title: String, isArchived: Bool = false) -> AstraTaskIntentRecord {
        AstraTaskIntentRecord(
            id: UUID(), title: title, workspaceID: UUID(), workspaceName: "Example", status: .completed,
            isDone: false, updatedAt: Date(), isArchived: isArchived
        )
    }

    @Test("A list that ASTRA offers has no archived workspace and none of its tasks")
    func offered() {
        let workspaces = [workspace("Old site", isArchived: true), workspace("Site")]
        let tasks = [task("Old", isArchived: true), task("New")]
        #expect(AstraWorkspaceIntentRules.offered(workspaces).map(\.name) == ["Site"])
        #expect(AstraWorkspaceIntentRules.offered(tasks).map(\.title) == ["New"])
        #expect(AstraWorkspaceIntentRules.matching("  ", in: workspaces).map(\.name) == ["Site"])
        #expect(AstraWorkspaceIntentRules.matching("", in: tasks).map(\.title) == ["New"])
    }

    @Test("A name finds an archived one too, after those in use")
    func named() {
        let workspaces = [workspace("Old site", isArchived: true), workspace("Site"), workspace("Reports")]
        #expect(AstraWorkspaceIntentRules.matching(" SITE ", in: workspaces).map(\.name) == ["Site", "Old site"])
        let tasks = [task("Old export", isArchived: true), task("Export")]
        #expect(AstraWorkspaceIntentRules.matching("export", in: tasks).map(\.title) == ["Export", "Old export"])
    }

    @Test("An intent that starts work in an archived workspace fails with a reason")
    func refusal() throws {
        let old = workspace("Old site", isArchived: true), site = workspace("Site")
        #expect(throws: AstraWorkspaceArchivedError()) {
            try AstraWorkspaceIntentRules.requireInUse(old.id, in: [old, site])
        }
        try AstraWorkspaceIntentRules.requireInUse(site.id, in: [old, site])
        #expect(AstraWorkspaceArchivedError().localizedDescription
            == "This workspace is archived. Restore it in ASTRA first.")
    }
}
