import AppKit
import SwiftUI
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

private final class AttachmentProbeFileManager: FileManager, @unchecked Sendable {
    private let lock = NSLock()
    private var mainThreadProbes = 0
    var checkedMainThread: Bool { lock.withLock { mainThreadProbes > 0 } }
    override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        if Thread.isMainThread { lock.withLock { mainThreadProbes += 1 } }
        return FileManager.default.fileExists(atPath: path, isDirectory: isDirectory)
    }
}

/// What a view with `shelfAttachmentHistory` was last told.
@MainActor
private final class LoadedAttachments {
    private(set) var paths: [String] = []
    private(set) var loadCount = 0
    func load(_ paths: [String]) {
        self.paths = paths
        loadCount += 1
    }
}

@Suite("Shelf attachment history invalidation", .serialized)
@MainActor
struct ShelfAttachmentHistoryTests {
    private static var retained: [Any] = []

    private func settle(until condition: () -> Bool, turns: Int = 400) async {
        for _ in 0..<turns {
            if condition() { return }
            _ = await MainActor.run {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Only this task's attachment changes invalidate the history projection")
    func unrelatedChangesStayQuiet() {
        let taskID = UUID()
        func event(task: UUID? = nil, type: String, payload: String = "") -> DurableTaskEventInsertion {
            .init(taskID: task ?? taskID, eventID: UUID(), type: type, payload: payload, timestamp: Date())
        }
        #expect(ShelfAttachmentHistoryRefreshPolicy.affectsAttachments(event(type: "user.attachments"), taskID: taskID))
        #expect(ShelfAttachmentHistoryRefreshPolicy.affectsAttachments(
            event(type: TaskPlanConversationEventTypes.userMessage, payload: "Attached files:\n- /tmp/legacy.txt"), taskID: taskID))
        #expect(!ShelfAttachmentHistoryRefreshPolicy.affectsAttachments(event(task: UUID(), type: "user.attachments"), taskID: taskID))
        #expect(!ShelfAttachmentHistoryRefreshPolicy.affectsAttachments(event(type: "user.message", payload: "Plain text"), taskID: taskID))
        #expect(!ShelfAttachmentHistoryRefreshPolicy.affectsAttachments(
            event(type: "agent.response", payload: "Attached files:\n- /tmp/quoted.txt"), taskID: taskID))
    }

    /// A window with a view that asks for the attachments of a task.
    private func window(_ host: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        return window
    }

    private func view(
        of task: AgentTask, _ loaded: LoadedAttachments, in container: ModelContainer
    ) -> some View {
        Color.clear
            .shelfAttachmentHistory(task: task) { _, paths in loaded.load(paths) }
            .modelContainer(container)
    }

    @Test("Attachments resolve away from the UI actor and join the inputs of the task")
    func attachmentsResolveOffMainActor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("astra-shelf-roots-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("docs.html")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("reference.txt")
        try "Synthetic reference".write(to: file, atomically: true, encoding: .utf8)
        let manager = AttachmentProbeFileManager()
        let paths = [folder.path, file.path, file.path, directory.appendingPathComponent("missing").path, ""]
        let history = await ShelfAttachmentRootResolver.resolve(paths: paths, fileManager: manager)
        #expect(!manager.checkedMainThread)
        #expect(history.map(\.path) == [folder.path, file.path])
        #expect(history.map(\.isDirectory) == [true, false])
        let workspace = WorkspaceFileRoot(id: "workspace", kind: .primary,
            title: "Workspace", path: directory.path, isDirectory: true)
        let initialInput = WorkspaceFileRoot(id: "initial", kind: .input,
            title: "Input 1", path: file.path, isDirectory: false)
        let combined = ShelfAttachmentRootResolver.merging(history, into: [initialInput, workspace])
        #expect(combined.map(\.path) == [file.path, folder.path, directory.path])
        #expect(combined.map(\.title) == ["Input 1", "Input 2", "Workspace"])
    }

    @Test("Switching between imported copies with the same UUID reads the attachments of the visible one")
    func importedCopySelectionChangesOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-shelf-copy-\(UUID())")
        let workspaceURL = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalURL = root.appendingPathComponent("original.txt")
        let copyURL = root.appendingPathComponent("copy.txt")
        for url in [originalURL, copyURL] { try "Synthetic".write(to: url, atomically: true, encoding: .utf8) }
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let workspace = Workspace(name: "Copies", primaryPath: workspaceURL.path)
        let original = AgentTask(title: "Original", goal: "Original", workspace: workspace)
        let copy = AgentTask(title: "Copy", goal: "Copy", workspace: workspace)
        copy.id = original.id
        context.insert(workspace); context.insert(original); context.insert(copy)
        for (task, path) in [(original, originalURL.path), (copy, copyURL.path)] {
            TaskEventInsertionService.insert(TaskEvent(task: task, type: "user.message", payload: "Inspect"),
                attachmentPaths: [path], into: context)
        }
        try context.save()
        let loaded = LoadedAttachments()
        let host = NSHostingView(rootView: view(of: original, loaded, in: container))
        let window = window(host)
        Self.retained.append(contentsOf: [container, context, loaded, host, window])
        defer { window.orderOut(nil); window.contentView = nil; host.removeFromSuperview() }
        await settle(until: { loaded.paths == [originalURL.path] })
        #expect(loaded.paths == [originalURL.path])
        host.rootView = view(of: copy, loaded, in: container)
        await settle(until: { loaded.paths == [copyURL.path] })
        #expect(loaded.paths == [copyURL.path])
        // A rapid return cannot let the superseded read bring the original's paths back.
        let loads = loaded.loadCount
        host.rootView = view(of: original, loaded, in: container)
        host.rootView = view(of: copy, loaded, in: container)
        await settle(until: { loaded.loadCount > loads }, turns: 40)
        #expect(loaded.paths == [copyURL.path])
    }

    @Test("An open file tree receives a persisted attachment while the task status stays unchanged",
          arguments: [TaskPlanConversationEventTypes.userMessage, "user.message"])
    func attachmentAppearsWithoutLifecycleChange(messageType: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-shelf-history-\(UUID())")
        let workspaceURL = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let attachment = root.appendingPathComponent("late-attachment.txt")
        try "Synthetic attachment added while planning.".write(to: attachment, atomically: true, encoding: .utf8)
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Shelf", primaryPath: workspaceURL.path)
        let task = AgentTask(title: "Planning", goal: "Inspect an attachment", workspace: workspace)
        task.status = .draft
        context.insert(workspace)
        context.insert(task)
        try context.save()
        let loaded = LoadedAttachments()
        let host = NSHostingView(rootView: view(of: task, loaded, in: container))
        let window = window(host)
        Self.retained.append(contentsOf: [container, context, loaded, host, window])
        defer { window.orderOut(nil); window.contentView = nil; host.removeFromSuperview() }
        await settle(until: { loaded.loadCount > 0 })
        #expect(loaded.loadCount > 0 && loaded.paths.isEmpty)
        let status = task.status
        let message = TaskEvent(task: task, type: messageType, payload: "What is this?")
        TaskEventInsertionService.insert(message, attachmentPaths: [attachment.path], into: context)
        try context.save()

        await settle(until: { !loaded.paths.isEmpty })
        #expect(task.status == status)
        #expect(loaded.paths == [attachment.path])
        #expect(task.inputs.isEmpty, "Follow-up attachment events remain the durable owner")
    }
}
