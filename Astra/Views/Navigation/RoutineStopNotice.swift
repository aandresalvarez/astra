import SwiftUI

/// Above the title of a routine that a capability stopped: the same repair as
/// on the page Capabilities.
struct RoutineStopNotice: View {
    let stop: RoutineStop
    let openCapabilities: () -> Void

    var body: some View {
        switch stop.notice {
        case .repair(let problem):
            WorkspacePageCard { CapabilityRepairNotice(problem: problem, place: .row) }
                // Another problem is another notice, with empty fields.
                .id(problem.id)
        case .openCapabilities:
            CapabilityRepairCard(
                words: CapabilityRepairWords(RoutinePageText.stopTitle, RoutinePageText.stopDetail),
                mark: .attention
            ) {
                CapabilityRepairPrimaryButton("Open capabilities", action: openCapabilities)
            } below: {}
        case .none:
            EmptyView()
        }
    }
}
