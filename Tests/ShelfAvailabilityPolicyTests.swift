import Testing
@testable import ASTRA

@Suite("Shelf availability policy")
struct ShelfAvailabilityPolicyTests {
    @Test("Policy allows Plan only for an open task with plan content")
    func policyAllowsPlanOnlyForOpenTaskWithPlanContent() {
        let policy = ShelfAvailabilityPolicy()

        #expect(!policy.canPresent(.plan, in: context(hasPlanContent: true)))
        #expect(!policy.canPresent(.plan, in: context(hasShelf: true)))
        #expect(policy.canPresent(.plan, in: context(hasShelf: true, hasPlanContent: true)))
    }

    @Test("Policy allows Files and Browser wherever there is a shelf", arguments: [ShelfID.files, .browser])
    func policyAllowsFilesAndBrowserWithAShelf(shelfID: ShelfID) {
        let policy = ShelfAvailabilityPolicy()

        #expect(!policy.canPresent(shelfID, in: context()))
        #expect(!policy.canPresent(shelfID, in: context(activeShelfID: shelfID)))
        #expect(policy.canPresent(shelfID, in: context(hasShelf: true)))
    }

    @Test("Policy allows Query only when the task has a query affordance")
    func policyAllowsQueryOnlyWhenTaskHasQueryAffordance() {
        let policy = ShelfAvailabilityPolicy()

        #expect(!policy.canPresent(.query, in: context(hasQueryShelfContent: true)))
        #expect(!policy.canPresent(.query, in: context(hasShelf: true)))
        #expect(policy.canPresent(.query, in: context(hasShelf: true, hasQueryShelfContent: true)))
        #expect(policy.canPresent(.query, in: context(hasShelf: true, activeShelfID: .query)))
    }

    @Test("Policy rejects a disabled shelf")
    func policyRejectsDisabledShelf() {
        let policy = ShelfAvailabilityPolicy(disabledShelfIDs: [.browser])

        #expect(!policy.canPresent(.browser, in: context(hasShelf: true)))
        #expect(!policy.canPresent(.browser, in: context(hasShelf: true, activeShelfID: .browser)))
        #expect(policy.canPresent(.files, in: context(hasShelf: true)))
    }

    @Test("Policy preserves App Preview only during Studio")
    func policyPreservesAppPreviewOnlyDuringStudio() {
        let policy = ShelfAvailabilityPolicy()

        #expect(!policy.canPresent(.appPreview, in: context(
            hasShelf: true, hasPlanContent: true, hasQueryShelfContent: true
        )))
        #expect(policy.canPresent(.appPreview, in: context(isComposingWorkspaceApp: true)))
        #expect(!ShelfAvailabilityPolicy(disabledShelfIDs: [.appPreview])
            .canPresent(.appPreview, in: context(isComposingWorkspaceApp: true)))
    }

    @Test("Loading policy preserves default shelf availability for pack-enabled workspaces")
    func loadingPolicyPreservesDefaultShelfAvailabilityForPackEnabledWorkspaces() {
        let policy = ShelfAvailabilityPolicy.loadingForPackEnabledWorkspace()
        let defaultPolicy = ShelfAvailabilityPolicy()
        let permissiveContext = context(
            hasShelf: true,
            hasPlanContent: true,
            hasQueryShelfContent: true,
            isComposingWorkspaceApp: true
        )

        for shelfID in ShelfID.allCases {
            #expect(
                policy.canPresent(shelfID, in: permissiveContext)
                    == defaultPolicy.canPresent(shelfID, in: permissiveContext)
            )
        }
    }

    private func context(
        hasShelf: Bool = false,
        hasPlanContent: Bool = false,
        hasQueryShelfContent: Bool = false,
        isComposingWorkspaceApp: Bool = false,
        activeShelfID: ShelfID? = nil
    ) -> ShelfAvailabilityPolicy.Context {
        ShelfAvailabilityPolicy.Context(
            hasShelf: hasShelf,
            hasPlanContent: hasPlanContent,
            hasQueryShelfContent: hasQueryShelfContent,
            isComposingWorkspaceApp: isComposingWorkspaceApp,
            activeShelfID: activeShelfID
        )
    }
}
