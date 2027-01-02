import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The row over the page in a real window: a task sends its controls again for
/// each key typed in its composer.
@Suite("Workspace shell in a window", .serialized)
@MainActor
struct WorkspaceShellHostedTests {
    /// Retained for the process: a view with a query that outlives its
    /// container traps in a later suite.
    private static var retained: [ModelContainer] = []

    @Test("A streamed answer does not run the header")
    func streamedAnswerDoesNotRunTheHeader() async throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        let tasks = (0..<3).map { AgentTask(title: "Example task \($0)", goal: "example", workspace: workspace) }
        for task in tasks {
            task.status = .completed
            context.insert(task)
        }
        let open = tasks[0]
        open.status = .running
        context.insert(TaskTurnRequest(task: open, messageEventID: UUID(), sequence: 1, state: .running))
        try context.save()

        let model = WorkspaceBarActivityModel()
        let rows = WorkspaceShellCapabilityRows()
        // Loaded, so the header does not read the library of this Mac.
        rows[workspace] = []
        let counter = Counter()
        let header = WorkspaceShellHeader(
            workspace: workspace, section: .tasks, openTask: open, isDetailsShown: false,
            activityModel: model, capabilityRows: rows, contextDrafts: WorkspaceContextDraftStore(),
            actions: .none
        )
        let host = NSHostingView(rootView: WorkspaceShellDetail(header: header, trailing: EmptyView()) {
            Color.clear
                .preference(
                    key: WorkspaceShellTaskControls.Key.self,
                    value: WorkspaceShellTaskControls(
                        menu: AnyView(HeaderPassProbe(counter: counter)), view: AnyView(EmptyView())
                    )
                )
                .background { WorkspaceBarActivityFeed(model: model) }
        }.modelContainer(container))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        // The views change in a turn of the run loop. The store and the counts
        // follow in tasks of the main actor, which run while the test waits.
        func turn() async throws {
            turnRunLoop()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        for _ in 0..<200 where counter.rows == 0 || model.taskCount(in: workspace.id) == nil { try await turn() }
        for _ in 0..<20 { try await turn() }
        #expect(model.taskCount(in: workspace.id) == 3)
        let passes = counter.rows
        #expect(passes > 0)

        let version = model.taskStore.tasksVersion
        let writes = 50
        for index in 0..<writes {
            open.updatedAt = Date().addingTimeInterval(Double(index))
            try await turn()
        }
        for _ in 0..<600 where model.taskStore.tasksVersion == version { try await turn() }
        #expect(model.taskStore.tasksVersion != version)
        for _ in 0..<60 { try await turn() }
        // The fault ran the header once for each write. Other suites in the same
        // process can run a view in a window once or twice for reasons of their
        // own, so a few passes prove nothing.
        #expect(counter.rows - passes < writes / 5)

        // The probe sees a pass of the header: its name of the task is new.
        let settled = counter.rows
        open.title = "Another name"
        for _ in 0..<200 where counter.rows == settled { try await turn() }
        #expect(counter.rows > settled)
    }

    private func turnRunLoop() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }

    @Test("A typed key reaches the slots of the row and does not build the row again")
    func typedKeyDoesNotRebuildTheRow() throws {
        let typing = Typing()
        let counter = Counter()
        let host = NSHostingView(rootView: WorkspaceShellDetail(
            header: CountedHeader(section: .tasks, counter: counter),
            trailing: ShellProbe(name: "trailing", text: "")
        ) { TypingPage(typing: typing, counter: counter) })
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        func type(_ text: String) {
            typing.text = text
            for _ in 0..<60 where controls(in: host)?.text != text {
                turnRunLoop()
            }
        }
        // The row settles with the first controls it gets.
        type("first")
        #expect(controls(in: host)?.text == "first")
        let rows = counter.rows
        let pages = counter.pages

        for index in 0..<10 {
            type("key \(index)")
            #expect(controls(in: host)?.text == "key \(index)")
            #expect(probe("menu", in: host)?.text == "key \(index)")
        }
        #expect(counter.pages >= pages + 10)
        #expect(counter.rows == rows)
    }

    @Test("The part that fits itself is equal while the model is, whatever its closures")
    func fittedRowComparesTheModel() {
        let relay = WorkspaceHeaderRelay()
        func row(_ model: WorkspaceHeaderModel, _ panel: WorkspaceHeaderPanel? = nil) -> WorkspaceHeaderFittedRow {
            WorkspaceHeaderFittedRow(model: model, openPanel: panel, offers: [], relay: relay)
        }
        let model = WorkspaceHeaderModel(workspaceID: UUID(), workspaceName: "Sample data")
        #expect(row(model) == row(model))
        #expect(row(model) != row(model, .sections))
        var edited = model
        edited.editedSections = [.context]
        #expect(row(model) != row(edited))
        #expect(edited.pickerItems.filter(\.isEdited).map(\.section) == [.context])
    }

    @Test("An answer shows the details, and the details show the preview of the next message on the page of their task")
    func detailsAndPageAskEachOther() throws {
        let task = AgentTask(title: "Example", goal: "example")
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        container.mainContext.insert(task)
        try container.mainContext.save()
        let page = PageRequests()
        let details = TaskDetailsModel()
        let host = NSHostingView(
            rootView: PageWithRequests(task: task, page: page)
                .environment(\.showTaskDetails) { page.detailsShown += 1 }
                .environment(details)
        )
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        for _ in 0..<5 { turnRunLoop() }
        for count in 1...2 {
            page.wantsDetails = true
            for _ in 0..<100 where page.detailsShown < count { turnRunLoop() }
            #expect(page.detailsShown == count)
            #expect(!page.wantsDetails)

            details.showContextPreview(of: task)
            for _ in 0..<100 where !page.showsPreview { turnRunLoop() }
            #expect(page.showsPreview)
            page.showsPreview = false
        }
    }

    private func controls(in view: NSView) -> ShellProbeView? { probe("controls", in: view) }

    private func probe(_ name: String, in view: NSView) -> ShellProbeView? {
        if let probe = view as? ShellProbeView, probe.name == name { return probe }
        for child in view.subviews {
            if let probe = probe(name, in: child) { return probe }
        }
        return nil
    }
}

@MainActor
private final class PageRequests: ObservableObject {
    @Published var wantsDetails = false
    @Published var showsPreview = false
    var detailsShown = 0
}

private struct PageWithRequests: View {
    let task: AgentTask
    @ObservedObject var page: PageRequests

    var body: some View {
        Color.clear.modifier(TaskDetailsRequests(
            task: task, wantsDetails: $page.wantsDetails, showsContextPreview: $page.showsPreview
        ))
    }
}

@MainActor
private final class Typing: ObservableObject {
    @Published var text = ""
}

@MainActor
private final class Counter {
    var rows = 0
    var pages = 0
}

/// Runs when the header does: each pass of the header makes a new menu for the
/// open task, and hands it to the slot beside its name.
private struct HeaderPassProbe: View {
    let counter: Counter
    @Environment(\.workspaceShellTaskMenu) private var menu

    var body: some View {
        let _ = {
            _ = menu
            counter.rows += 1
        }()
        Color.clear.frame(width: 40, height: 20)
    }
}

private extension WorkspaceShellHeaderActions {
    static var none: Self {
        Self(
            openSection: { _ in }, newTask: {}, renameWorkspace: { _ in }, editWorkspace: { _ in },
            archiveWorkspace: { _ in }, restoreWorkspace: { _ in }, deleteWorkspaceForever: { _ in },
            openTask: { _ in }, toggleTaskDone: { _ in }, toggleDetails: {},
            runTask: { _ in }, cancelTask: { _ in }, cancelQueuedMessage: { _, _ in }, retryTask: { _ in },
            deleteTask: { _ in }
        )
    }
}

private struct CountedHeader: View, Equatable {
    let section: WorkspaceSection
    let counter: Counter

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.section == rhs.section }

    var body: some View {
        let _ = { counter.rows += 1 }()
        HStack {
            WorkspaceShellTaskMenuSlot()
            WorkspaceShellTaskControlsSlot()
            WorkspaceShellTrailingSlot()
        }
    }
}

private struct TypingPage: View {
    @ObservedObject var typing: Typing
    let counter: Counter

    var body: some View {
        let _ = { counter.pages += 1 }()
        Color.clear.preference(
            key: WorkspaceShellTaskControls.Key.self,
            value: WorkspaceShellTaskControls(
                menu: AnyView(ShellProbe(name: "menu", text: typing.text)),
                view: AnyView(ShellProbe(name: "controls", text: typing.text))
            )
        )
    }
}

private struct ShellProbe: NSViewRepresentable {
    let name: String
    let text: String

    func makeNSView(context: Context) -> ShellProbeView { ShellProbeView(name: name) }
    func updateNSView(_ nsView: ShellProbeView, context: Context) { nsView.text = text }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShellProbeView, context: Context) -> CGSize? {
        CGSize(width: 40, height: 20)
    }
}

private final class ShellProbeView: NSView {
    let name: String
    var text = ""

    init(name: String) {
        self.name = name
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}
