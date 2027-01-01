import SwiftUI
import SwiftData

/// Says that rows of `Model` changed, on macOS 14 only.
///
/// `ModelContext.didSave` does not arrive there every time, while a query does
/// run again (see `SidebarTaskLegacyChangeSignal`). Put it behind a view that
/// listens to `didSave`. On newer systems it is nothing.
struct SonomaSaveSignal<Model: PersistentModel>: View {
    /// Runs more often than rows change, so it must look before it acts.
    let onChange: @MainActor () -> Void

    var body: some View {
        if #available(macOS 15, *) {
            EmptyView()
        } else {
            QueryChangeSignal<Model>(onChange: onChange)
        }
    }
}

/// The part that macOS 14 uses. Apart, so that a test can show it on any system.
struct QueryChangeSignal<Model: PersistentModel>: View {
    @Query private var rows: [Model]
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        var descriptor = FetchDescriptor<Model>()
        descriptor.fetchLimit = 1
        _rows = Query(descriptor)
        self.onChange = onChange
    }

    var body: some View {
        let _ = rows.count
        // A body must not change a model: the action runs after it.
        let _ = Task { onChange() }
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
    }
}
