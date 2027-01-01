import SwiftData
import SwiftUI
import ASTRAModels

/// Keeps `WorkspaceBarActivityModel` up to date while the bar is on screen, wide
/// or narrow.
///
/// It is a view of its own because it reads the version of the task store, which
/// moves several times a second while a task streams. Only this empty body runs
/// then. The bar and the header read the counts.
struct WorkspaceBarActivityFeed: View {
    let model: WorkspaceBarActivityModel

    @Query private var turnRequests: [TaskTurnRequest]
    @Environment(\.modelContext) private var modelContext
    @Environment(\.capabilityAttention) private var attention

    init(model: WorkspaceBarActivityModel) {
        self.model = model
        _turnRequests = Self.liveRequests()
    }

    /// Only requests that have not ended: the table keeps every request ever
    /// sent. The literals are the ended cases of `TaskTurnRequestState`, which a
    /// predicate cannot reach.
    static func liveRequests() -> Query<TaskTurnRequest, [TaskTurnRequest]> {
        Query(
            filter: #Predicate<TaskTurnRequest> {
                $0.stateRawValue != "completed"
                    && $0.stateRawValue != "failed"
                    && $0.stateRawValue != "cancelled"
            },
            sort: \TaskTurnRequest.submittedAt,
            order: .reverse
        )
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear {
                model.stops = attention?.stops
                model.taskStore.loadIfNeeded(context: modelContext)
                model.refresh(requests: turnRequests)
            }
            .onDisappear { model.cancelScheduledRefresh() }
            .onChange(of: modelContext) { model.taskStore.refreshNow(context: modelContext) }
            .onChange(of: model.version(requests: turnRequests)) {
                model.scheduleRefresh(requests: turnRequests)
            }
            .onChange(of: attention?.stops.byTask) { model.refresh(requests: turnRequests) }
            .onChange(of: model.waits) { model.refresh(requests: turnRequests) }
            .background { SidebarTaskLegacyChangeSignal(store: model.taskStore) }
    }
}
