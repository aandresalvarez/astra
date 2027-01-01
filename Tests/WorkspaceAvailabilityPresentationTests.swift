import Testing
@testable import ASTRA

@Suite("Workspace availability presentation")
struct WorkspaceAvailabilityPresentationTests {

    @Test("Copy constants match the proposed first-run hierarchy")
    func copyConstantsAreStable() {
        #expect(WorkspaceAvailabilityPresentation.sidebarEmptyPlaceholder == "Workspaces will appear here.")
        #expect(WorkspaceAvailabilityPresentation.onboardingTitle == "Add your first workspace")
        #expect(WorkspaceAvailabilityPresentation.onboardingBody == "Create a workspace or import an existing folder.")
        #expect(WorkspaceAvailabilityPresentation.onboardingFootnote == "ASTRA reopens it automatically next time.")
    }
}
