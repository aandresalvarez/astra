import Testing
@testable import ASTRA

@Suite("Workspace folder in the Finder")
struct WorkspaceFinderDestinationTests {
    @Test("An unconfigured workspace never resolves to the process working directory",
          arguments: ["", " ", "\n\t"])
    func missingFolder(path: String) {
        #expect(WorkspaceFinderDestination.url(for: path) == nil)
    }

    @Test("Configured paths retain spaces and non-ASCII folder names")
    func configuredFolder() {
        let path = "/tmp/Proyecto Año Nuevo"
        #expect(WorkspaceFinderDestination.url(for: path)?.path == path)
    }
}
