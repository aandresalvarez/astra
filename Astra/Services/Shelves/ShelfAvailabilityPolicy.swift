import Foundation

struct ShelfAvailabilityPolicy: Equatable {
    struct Context: Equatable {
        /// Every page of a workspace has a shelf, and so has an open task. A page
        /// over all workspaces has none.
        var hasShelf: Bool
        var hasPlanContent: Bool
        var hasQueryShelfContent: Bool
        var isComposingWorkspaceApp: Bool
        var activeShelfID: ShelfID?
    }

    private let registeredShelfIDs: Set<ShelfID>
    private let disabledShelfIDs: Set<ShelfID>

    init(
        descriptors: [ShelfDescriptor] = CoreShelfRegistry.allDescriptors,
        disabledShelfIDs: Set<ShelfID> = []
    ) {
        self.registeredShelfIDs = Set(descriptors.map(\.id))
        self.disabledShelfIDs = disabledShelfIDs
    }

    static func loadingForPackEnabledWorkspace(
        descriptors: [ShelfDescriptor] = CoreShelfRegistry.allDescriptors
    ) -> ShelfAvailabilityPolicy {
        ShelfAvailabilityPolicy(descriptors: descriptors)
    }

    func canPresent(_ shelfID: ShelfID, in context: Context) -> Bool {
        guard isRegisteredAndEnabled(shelfID) else { return false }

        switch shelfID {
        case .plan:
            return context.hasShelf && context.hasPlanContent
        case .files, .browser:
            return context.hasShelf
        case .query:
            return context.hasShelf && hasQueryAffordance(in: context)
        case .appPreview:
            return context.isComposingWorkspaceApp
        }
    }

    private func isRegisteredAndEnabled(_ shelfID: ShelfID) -> Bool {
        registeredShelfIDs.contains(shelfID) && !disabledShelfIDs.contains(shelfID)
    }

    private func hasQueryAffordance(in context: Context) -> Bool {
        context.activeShelfID == .query || context.hasQueryShelfContent
    }
}
