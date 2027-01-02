import AppKit
import Observation
import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// What one read of the open task finds.
struct TaskDetailsFiles: Equatable, Sendable {
    /// The files it made.
    var outputs = WorkspaceRailSectionPresentation.OutputFacts()
    /// What the person gave to it.
    var attached: [TaskDetailsAttachment] = []
    /// Its folder, while there is one.
    var folder: String?
    var lastRun: TaskDetailsUsage.LastRun?

    /// The folder of a task, which can be there before its first run. Nil also
    /// for a task without a workspace, which has no place for one. It looks at
    /// the disk, so a view that is drawn often does not ask.
    @MainActor
    static func existingFolder(of task: AgentTask) -> String? {
        task.isLive ? existing(TaskWorkspaceAccess(task: task).taskFolder) : nil
    }

    static func existing(_ folder: String) -> String? {
        FileManager.default.fileExists(atPath: folder) ? folder : nil
    }
}

/// The files of the open task, and its last run.
///
/// A running task writes its row many times a second, and one read walks its
/// folder and its whole history. So a new task and a new status are read at
/// once, and the changes between them together, after a pause.
@MainActor
@Observable
final class TaskDetailsOutputsLoader {
    typealias Files = TaskDetailsFiles
    typealias Read = @Sendable (Request) async throws -> Files
    typealias Sleep = @Sendable (Duration) async throws -> Void

    struct Request: Sendable {
        let scope: TaskAttachmentHistoryScope
        let inputs: [String]
        let workspacePath: String
        let container: ModelContainer
    }

    private var loaded: (scope: TaskAttachmentHistoryScope, files: Files)?

    @ObservationIgnored private var task: AgentTask?
    @ObservationIgnored private var scope: TaskAttachmentHistoryScope?
    @ObservationIgnored private var lastStatus: String?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var isReading = false
    @ObservationIgnored private var changedDuringRead = false
    @ObservationIgnored private var lastRead = Duration.zero
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let sleep: Sleep

    init(
        read: @escaping Read = { try await TaskDetailsOutputsLoader.readFiles($0) },
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.read = read
        self.sleep = sleep
    }

    /// Nil until the files of this very task are read.
    func files(of task: AgentTask) -> Files? {
        guard let loaded, loaded.scope == TaskAttachmentHistoryScope(task: task) else { return nil }
        return loaded.files
    }

    /// Something in the task's row changed.
    func taskChanged(_ task: AgentTask) {
        guard task.isLive else { return }
        let scope = TaskAttachmentHistoryScope(task: task)
        let status = task.status.rawValue
        let isOtherTask = scope != self.scope
        let isOtherStatus = status != lastStatus
        self.task = task
        self.scope = scope
        lastStatus = status
        if isOtherTask {
            loaded = nil
            lastRead = .zero
        }
        if isOtherTask || isOtherStatus {
            start(after: .zero)
        } else if isReading {
            changedDuringRead = true
        } else if work == nil {
            start(after: Self.pause(afterReadOf: lastRead))
        }
    }

    /// Nobody looks any more. The files stay, so the same task shows them at
    /// once when it comes back, and is read again.
    func stop() {
        work?.cancel()
        work = nil
        isReading = false
        changedDuringRead = false
        lastStatus = nil
        task = nil
    }

    func letGo(of deleted: TaskDetailsDeletion) {
        guard let task, deleted.contains(task) else { return }
        stop()
        scope = nil
        loaded = nil
    }

    /// A folder that is slow to read is read less often.
    static func pause(afterReadOf duration: Duration) -> Duration { max(.seconds(3), duration * 10) }

    private func start(after pause: Duration) {
        work?.cancel()
        isReading = false
        changedDuringRead = false
        work = Task { [weak self] in await self?.run(after: pause) }
    }

    /// A cancelled run leaves everything to the run that took its place.
    private func run(after pause: Duration) async {
        if pause > .zero {
            do { try await sleep(pause) } catch { return }
        }
        guard !Task.isCancelled else { return }
        guard let request = request() else {
            work = nil
            return
        }
        isReading = true
        let start = ContinuousClock.now
        var files: Files?
        do {
            files = try await read(request)
        } catch is CancellationError {
            return
        } catch {
            AppLogger.error("Task outputs could not be read: \(error.localizedDescription)", category: "UI")
        }
        guard !Task.isCancelled else { return }
        isReading = false
        work = nil
        lastRead = ContinuousClock.now - start
        if let files, files != loaded?.files || request.scope != loaded?.scope { loaded = (request.scope, files) }
        if changedDuringRead { self.start(after: Self.pause(afterReadOf: lastRead)) }
    }

    private func request() -> Request? {
        guard let task, task.isLive, let container = task.modelContext?.container else { return nil }
        return Request(
            scope: TaskAttachmentHistoryScope(task: task),
            inputs: task.inputs,
            workspacePath: TaskWorkspaceAccess(task: task).effectiveWorkspacePath,
            container: container
        )
    }

    nonisolated static func readFiles(_ request: Request) async throws -> Files {
        let read = Task.detached(priority: .userInitiated) {
            let context = ModelContext(request.container)
            context.autosaveEnabled = false
            let folder = WorkspaceFileLayout.readableTaskFolder(
                workspacePath: request.workspacePath, taskID: request.scope.taskID
            )
            let files = try TaskHeaderFilesReader.facts(
                scope: request.scope, inputs: request.inputs, taskFolder: folder,
                workspacePath: request.workspacePath, modelContext: context
            )
            return TaskDetailsFiles(
                outputs: WorkspaceRailOutputPresentation.facts(from: files),
                attached: TaskDetailsAttachment.list(inputs: request.inputs, messagePaths: files.messagePaths),
                folder: TaskDetailsFiles.existing(folder),
                lastRun: try TaskDetailsUsage.LastRun.read(of: request.scope.ownerID, in: context)
            )
        }
        return try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
    }
}

/// Reads the row of the task, which a streamed answer changes many times a
/// second, so that nothing else in the column has to.
struct TaskDetailsOutputsTrigger: View {
    let task: AgentTask
    let loader: TaskDetailsOutputsLoader

    var body: some View {
        if task.isLive {
            Color.clear.onChange(
                of: WorkspaceRailOutputPresentation.ReadKey(task: task), initial: true
            ) { loader.taskChanged(task) }
        }
    }
}

struct TaskDetailsOutputsGroup: View {
    let task: AgentTask
    let loader: TaskDetailsOutputsLoader
    let relay: TaskDetailsRelay

    var body: some View {
        if task.isLive, let files = loader.files(of: task), !files.outputs.files.isEmpty {
            TaskDetailsOutputList(files: files.outputs, folder: files.folder) { relay.actions.openOutput($0) }
        }
    }
}

struct TaskDetailsOutputList: View {
    let files: WorkspaceRailSectionPresentation.OutputFacts
    /// Where the task keeps what it makes.
    var folder: String?
    let open: (String) -> Void

    @State private var showsAll = false

    /// The files are newest first, each once.
    static func rows(
        _ facts: WorkspaceRailSectionPresentation.OutputFacts, showsAll: Bool
    ) -> [(path: String, name: String, symbolName: String)] {
        let count = TaskDetailsShortList.visibleCount(
            of: facts.files.count, limit: TaskDetailsShortList.outputLimit, showsAll: showsAll
        )
        return facts.files.prefix(count).map { file in
            (
                file.path,
                WorkspaceRailSectionPresentation.outputDisplayName(
                    file.path, duplicateBasenames: facts.duplicateNames
                ),
                file.destination.systemImage
            )
        }
    }

    var body: some View {
        let rows = Self.rows(files, showsAll: showsAll)
        TaskDetailsGroup(title: "Outputs", accessory: { folderButton }) {
            // Lazy: a task can have thousands, and the person can ask for all.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows, id: \.path) { row in
                    Button { open(row.path) } label: {
                        TaskDetailsRow(symbolName: row.symbolName, title: row.name, titleTruncation: .middle)
                    }
                    .buttonStyle(TaskDetailsRowButtonStyle())
                    .help("Open \(row.name) in the shelf")
                }
            }
            if rows.count < files.files.count {
                TaskDetailsShowAllButton(count: files.files.count) { showsAll = true }
            }
        }
    }

    @ViewBuilder
    private var folderButton: some View {
        if let folder {
            Button { NSWorkspace.shared.open(URL(fileURLWithPath: folder, isDirectory: true)) } label: {
                Image(systemName: "folder")
                    .font(Stanford.ui(12, weight: .medium))
                    .foregroundStyle(Stanford.workspaceAccent)
                    .frame(width: 22, height: 22, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open the task folder in Finder")
            .accessibilityLabel("Open the task folder in Finder")
        }
    }
}
