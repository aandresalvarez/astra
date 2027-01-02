import Testing
@testable import ASTRA

@Suite("Workspace folder editing")
@MainActor
struct WorkspaceFolderEditingTests {
    @Test("Removing a folder drops every spelling of it, and no other")
    func removalDropsEverySpelling() {
        let folders = [
            "/tmp/astra-review/docs",
            "/tmp/astra-review/./docs",
            " /tmp/astra-review/docs/ ",
            "/tmp/astra-review/notes"
        ]
        #expect(WorkspaceFolderEditing.remainingPaths(afterRemoving: "/tmp/astra-review/docs", from: folders)
            == ["/tmp/astra-review/notes"])
        #expect(WorkspaceFolderEditing.remainingPaths(afterRemoving: " ", from: folders) == folders)
    }
}
