import Combine
import SwiftData
import SwiftUI

/// The earlier changes that are saved but not finished, or not confirmed.
/// Reopening or another window's completion refreshes it; the action finishes
/// recovery without replaying input.
@MainActor
@Observable
final class PluginStateRecoveryList {
    private(set) var items: [PluginStateRecovery.Item] = []
    /// A change to the files of a capability waits.
    private(set) var filesWait = false
    private(set) var hasStarted = false

    var isEmpty: Bool { items.isEmpty && !filesWait }

    /// The pages of workspace navigation have no other place for a change to
    /// files, and say what is in the way.
    let isForPages: Bool

    @ObservationIgnored private lazy var service = CapabilityCatalogActionService()
    @ObservationIgnored private var modelContext: ModelContext?
    @ObservationIgnored private var report: (String) -> Void = { _ in }
    @ObservationIgnored private var changes: AnyCancellable?
    @ObservationIgnored private var fileReads = 0

    init(isForPages: Bool = false, service: CapabilityCatalogActionService? = nil) {
        self.isForPages = isForPages
        if let service { self.service = service }
    }

    func start(modelContext: ModelContext, onError: @escaping (String) -> Void) {
        report = onError
        guard !hasStarted else { return }
        hasStarted = true
        self.modelContext = modelContext
        // Held here and not by the view: while nothing waits, the section has
        // no view that could listen.
        let center = NotificationCenter.default
        changes = center.publisher(for: .capabilityCatalogPersistenceChanged)
            .merge(with: center.publisher(for: .capabilityPackagesChanged).filter { [isForPages] _ in isForPages })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        refresh()
    }

    func refresh() {
        guard let modelContext else { return }
        do {
            let pending = try service.pendingStateRecoveries(modelContext: modelContext)
            if pending != items { items = pending }
        } catch {
            report(isForPages
                ? "ASTRA could not read whether an earlier change is finished. Open this page again before you change more."
                : "ASTRA couldn't read plugin recovery. Reopen Plugins before making another change.")
        }
        guard isForPages else { return }
        fileReads += 1
        let turn = fileReads
        Task {
            let waits = await service.fileRecoveryIsPending(modelContext: modelContext)
            if turn == fileReads, waits != filesWait { filesWait = waits }
        }
    }

    /// True when it is finished. What is in the way goes to `onError`.
    @discardableResult
    func finish(_ item: PluginStateRecovery.Item) -> Bool {
        attempt(item.id) { try service.finishStateRecovery(item.id, modelContext: $0) }
    }

    @discardableResult
    func finishFiles() -> Bool {
        let isFinished = attempt(nil) { try service.finishFileRecovery(modelContext: $0) }
        if isFinished { filesWait = false }
        return isFinished
    }

    private func attempt(_ operation: UUID?, _ finish: (ModelContext) throws -> Void) -> Bool {
        guard let modelContext else { return false }
        defer { refresh() }
        do {
            try finish(modelContext)
            return true
        } catch {
            report(isForPages
                ? service.recoveryObstacle(after: error, operation: operation, modelContext: modelContext)
                : error.localizedDescription)
            return false
        }
    }

    func text(for item: PluginStateRecovery.Item) -> String {
        guard isForPages else { return item.message }
        return item.isSaved
            ? "An earlier change is saved, but not finished. Until it is, ASTRA makes no more changes in the same workspaces."
            : "ASTRA could not confirm that an earlier change was saved. Check it before you make the change again."
    }

    static let filesText = "An earlier change to the files of a capability is not finished. Until it is, ASTRA cannot change any capability."
}

/// One line for each of them, with its button. It takes no space while nothing
/// waits, also in a stack with spacing.
struct PluginStateRecoverySection: View {
    @State private var list: PluginStateRecoveryList
    private let onChanged: () -> Void
    private let onError: (String) -> Void
    @Environment(\.modelContext) private var modelContext

    /// - Parameters:
    ///   - list: for a view that also needs to know whether something waits.
    ///   - onChanged: one of them is finished. Not after a failure.
    ///   - onError: what is in the way.
    init(list: PluginStateRecoveryList? = nil, onChanged: @escaping () -> Void, onError: @escaping (String) -> Void) {
        _list = State(initialValue: list ?? PluginStateRecoveryList())
        self.onChanged = onChanged
        self.onError = onError
    }

    var body: some View {
        // `onAppear` of an empty `ForEach` never runs. This view does, once.
        if !list.hasStarted {
            Color.clear
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .onAppear { list.start(modelContext: modelContext, onError: onError) }
        }
        ForEach(list.items) { item in
            row(list.text(for: item)) { list.finish(item) }
        }
        if list.filesWait {
            row(PluginStateRecoveryList.filesText) { list.finishFiles() }
        }
    }

    private func row(_ text: String, finish: @escaping () -> Bool) -> some View {
        HStack(alignment: .top) {
            Text(text)
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.statusError)
                .fixedSize(horizontal: false, vertical: list.isForPages)
            Spacer()
            Button("Finish recovery") { if finish() { onChanged() } }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .tint(Stanford.lagunita)
        }
    }
}
