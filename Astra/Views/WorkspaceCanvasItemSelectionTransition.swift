import Foundation

enum WorkspacePlanCanvasPresentationTransition {
    static func cachedHasPlanContentAfterTargetValidation(
        previousTaskID: UUID?,
        targetTaskID: UUID,
        currentCachedHasPlanContent: Bool,
        targetHasPlanContent: Bool,
        ownerChanged: Bool = false
    ) -> Bool {
        !ownerChanged && previousTaskID == targetTaskID ? currentCachedHasPlanContent : targetHasPlanContent
    }
}
