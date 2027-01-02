import Foundation
import Testing

@Suite("TaskMainView crash regressions")
struct TaskMainViewCrashRegressionTests {
    @Test("TaskMainView defers selected-task refresh work out of view update callbacks")
    func taskMainViewDefersSelectedTaskRefreshWork() throws {
        let source = try fileText("Astra/Views/TaskMainView.swift")

        #expect(source.contains(".task(id: task.persistentModelID) {\n            await initializeDisplayedTaskState()\n        }"))
        #expect(source.contains("private func deferTaskViewMutation(_ operation: @escaping @MainActor () -> Void)"))
        #expect(!source.contains(".onChange(of: task.id) {\n            PerformanceTelemetry.log(\"chat_open_selected_task\""))
        #expect(!source.contains(".onAppear {\n            PerformanceTelemetry.log(\"chat_open_selected_task\""))
        // The observer callbacks are methods, kept out of `body`'s modifier
        // chain for the type-checker, and each defers before anything else.
        #expect(source.contains("onSnapshotChange: { noteThreadSnapshotChange() }"))
        #expect(source.contains("onGeneratedFilesChange: { noteGeneratedFilesChange() }"))
        #expect(source.contains("private func noteThreadSnapshotChange() {\n        deferTaskViewMutation {"))
        #expect(source.contains("private func noteGeneratedFilesChange() {\n        deferTaskViewMutation {"))
        let bottomStart = try #require(source.range(of: ".onPreferenceChange(ChatBottomPositionPreferenceKey.self)"))
        let topStart = try #require(source.range(of: ".onPreferenceChange(ChatTopPositionPreferenceKey.self)",
                                                range: bottomStart.upperBound..<source.endIndex))
        let bottomCallback = String(source[bottomStart.lowerBound..<topStart.lowerBound])
        let deferred = try #require(bottomCallback.range(of: "deferTaskViewMutation {"))
        let mutation = try #require(bottomCallback.range(of: "updateChatBottomState("))
        // Pure source/input measurements may be captured synchronously. The
        // state-changing operation must still be deferred out of the callback.
        #expect(deferred.lowerBound < mutation.lowerBound)
        #expect(source.contains(".onPreferenceChange(ChatTopPositionPreferenceKey.self) { topMinY in\n                    deferTaskViewMutation {"))
        #expect(!source.contains(".defaultScrollAnchor(.bottom)"))
        #expect(source.contains("guard isNowAtBottom != isChatAtBottom else { return }"))
    }

    @Test("Task policy details do not use missing SF Symbols")
    func taskPolicyDetailsAvoidMissingSFSymbols() throws {
        for path in [
            "Astra/Views/TaskMainView.swift",
            "Astra/Views/Components/ComposerToolbar.swift"
        ] {
            let source = try fileText(path)
            #expect(!source.contains("checklist.shield"), "\(path) should avoid symbols missing from the system symbol set")
        }
    }

    @Test("The details of a task set up their models outside SwiftUI lifecycle callbacks")
    func detailsSetupDefersViewModelMutation() throws {
        let owner = try fileText("Astra/Views/Navigation/TaskDetailsColumn.swift")
        for key in ["RepositoryContext(", "ContainerContext("] {
            #expect(owner.contains(".task(id: Rail.\(key)workspace: workspace, task: task)) {\n                guard await deferViewUpdate() else { return }"), "\(key)")
        }
        #expect(owner.contains("Task.sleep(for: .milliseconds(1))"))
        #expect(owner.contains("return !Task.isCancelled"))
        // The groups come and go with their facts. Only the column loads them.
        for path in ["TaskDetailsChangesGroup.swift", "TaskDetailsRunsInGroup.swift"] {
            let group = try fileText("Astra/Views/Navigation/\(path)")
            #expect(!group.contains(".setup("), "\(path)")
            #expect(!group.contains(".pauseRefresh()"), "\(path)")
        }
    }

    @Test("Canvas refresh signatures do not walk live task relationships in SwiftUI body")
    func canvasRefreshSignaturesAvoidLiveRelationshipWalks() throws {
        for path in [
            "Astra/Views/ContentView.swift",
            "Astra/Views/ContentViewObservers.swift",
            "Astra/Views/WorkspaceCanvasPanelView.swift"
        ] {
            let source = try fileText(path)
            #expect(!source.contains("selectedTask.runs.max"), "\(path) should not sort live task runs from body signatures")
            #expect(!source.contains("selectedTask.runs.count"), "\(path) should not count live task runs from body signatures")
            // The window reads it through `SelectedTaskCanvasObserver`, never in its own body.
            #expect(source.contains(path.hasSuffix("/ContentView.swift") ? "SelectedTaskCanvasObserver(" : "TaskCanvasRefreshSignature("),
                    "\(path) should use the value-snapshot canvas signature")
        }

        let signatureSource = try fileText("Astra/Views/TaskCanvasRefreshSignature.swift")
        #expect(!signatureSource.contains("task.events.count"), "Canvas refresh signatures should use scalar task tokens, not live event relationship counts")
        #expect(!signatureSource.contains("task.runs"), "Canvas refresh signatures should not walk live run relationships")
    }

    @Test("Composer capability snapshot loader reacts to approval changes without name-heavy signatures")
    func composerCapabilitySnapshotLoaderAvoidsStaleApprovalAndNameHeavySignatures() throws {
        let source = try fileText("Astra/Views/ComposerCapabilitySnapshot.swift")

        #expect(source.contains(".onReceive(NotificationCenter.default.publisher(for: .capabilityApprovalsChanged))"))
        #expect(source.contains("approvalRefreshID = UUID()"))
        #expect(source.contains("withTaskCancellationHandler"))
        #expect(source.contains("loadTask.cancel()"))
        #expect(source.contains("revisionSignature(for skill: Skill)"))
        #expect(!source.contains("\\($0.id.uuidString):\\($0.name)"))
    }

    @Test("Composer capability work stays out of large SwiftUI body views")
    func composerCapabilityWorkStaysOutOfLargeSwiftUIBodyViews() throws {
        for path in [
            "Astra/Views/ChatPanelView.swift",
            "Astra/Views/TaskMainView.swift"
        ] {
            let source = try fileText(path)
            #expect(!source.contains("@Query(filter: #Predicate<Skill> { $0.isGlobal == true })"), "\(path) should not own global skill queries")
            #expect(!source.contains("@Query(filter: #Predicate<Connector> { $0.isGlobal == true })"), "\(path) should not own global connector queries")
            #expect(!source.contains("@Query(filter: #Predicate<LocalTool> { $0.isGlobal == true })"), "\(path) should not own global tool queries")
            #expect(!source.contains("WorkspaceCapabilities("), "\(path) should not resolve capabilities from render-time computed properties")
            #expect(source.contains("ComposerCapabilitySnapshotLoader"), "\(path) should consume cached composer capability snapshots")
        }
    }

    @Test("A row of the details keeps its title from being squeezed by a long value")
    func detailsRowKeepsTitleFromBeingSqueezed() throws {
        let source = try fileText("Astra/Views/Navigation/TaskDetailsRows.swift")
        let rowStart = try #require(source.range(of: "struct TaskDetailsRow: View"))
        let titleStart = try #require(source[rowStart.upperBound...].range(of: "Text(title)"))
        let titleEnd = try #require(source[titleStart.upperBound...].range(of: "Spacer("))

        // The title is sized first, so a long value, such as the name of a
        // container, gives way.
        #expect(source[titleStart.lowerBound..<titleEnd.lowerBound].contains(".layoutPriority(1)"))
    }

    private func fileText(_ path: String) throws -> String {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }
}
