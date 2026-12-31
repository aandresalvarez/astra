import Foundation
import Observation
import SwiftData
import SwiftUI
import ASTRAModels

/// The workspaces, by name, for the window.
///
/// `ContentView` held this list in a `@Query`. A view with a query runs its body
/// again on a write to any type the queried one is related to, and every task
/// belongs to a workspace. `AgentEventRecorder` writes `updatedAt` for each
/// piece of a streamed answer, so each piece ran the whole window.
///
/// This store publishes when the rows or their order change: a workspace was
/// added, removed or renamed. A view observes for itself any other field it
/// reads off a workspace.
@MainActor
@Observable
final class WorkspaceListStore {
    /// Moves when `rows` holds other workspaces, or the same in another order.
    private var version = 0

    @ObservationIgnored private var rows: [Workspace] = []
    @ObservationIgnored private var published: [Workspace] = []
    @ObservationIgnored private var isStale = false
    @ObservationIgnored private var context: ModelContext?
    @ObservationIgnored private var changes: SidebarTaskChangeObservation?
    @ObservationIgnored private var pendingPublish: Task<Void, Never>?

    /// Reads of the table. A streamed answer must not add any.
    @ObservationIgnored private(set) var fetchCountForTesting = 0

    /// The list as a `@Query` would give it: complete on the first pass of a
    /// body, and never behind a save that this context has seen.
    func workspaces(in context: ModelContext) -> [Workspace] {
        _ = version
        if self.context !== context {
            bind(context)
            read()
            published = rows
        } else if isStale {
            read()
        }
        // A deletion that is not saved yet leaves the row here.
        return rows.contains { !$0.isLive } ? rows.filter(\.isLive) : rows
    }

    /// The table may have changed. A caller can be inside a save or a view
    /// update, so the read waits for the next turn or the next reader.
    func noteChange() {
        isStale = true
        guard pendingPublish == nil else { return }
        pendingPublish = Task { [weak self] in
            guard let self else { return }
            self.pendingPublish = nil
            self.publish()
        }
    }

    private func bind(_ context: ModelContext) {
        self.context = context
        changes = SidebarTaskChangeObservation(context: context, entity: "Workspace") { [weak self, weak context] _, _, _ in
            guard let self, let context, self.context === context else { return }
            self.noteChange()
        }
    }

    private func read() {
        guard let context else { return }
        isStale = false
        fetchCountForTesting += 1
        do {
            rows = try context.fetch(FetchDescriptor<Workspace>(sortBy: [SortDescriptor(\.name)]))
        } catch {
            // The list from before is out of date; an empty one would look as
            // if every workspace was deleted.
            PerformanceTelemetry.log("workspace_list_fetch_failed", level: .warning)
        }
        // A new name moves the row before it is saved.
        _ = changes?.track { rows.filter(\.isLive).map(\.name) }
    }

    private func publish() {
        if isStale { read() }
        guard !rows.elementsEqual(published, by: { $0 === $1 }) else { return }
        published = rows
        version &+= 1
    }
}

/// Save notifications on macOS 14 do not report every change (see
/// `SidebarTaskLegacyChangeSignal`), so there a query in a view of its own
/// tells the store. Newer systems never create it.
struct WorkspaceListLegacySignal: View {
    let store: WorkspaceListStore

    var body: some View {
        if #available(macOS 15, *) {
            EmptyView()
        } else {
            WorkspaceQuerySignal(store: store)
        }
    }
}

private struct WorkspaceQuerySignal: View {
    @Query(sort: \Workspace.name) private var workspaces: [Workspace]
    let store: WorkspaceListStore

    var body: some View {
        let _ = workspaces.count
        let _ = store.noteChange()
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
    }
}
