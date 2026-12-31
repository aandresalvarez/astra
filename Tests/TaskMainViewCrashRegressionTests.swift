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

    @Test("Right-rail setup work is deferred out of SwiftUI lifecycle callbacks")
    func rightRailSetupDefersViewModelMutation() throws {
        let owner = try fileText("Astra/Views/WorkspaceRailEnvironmentLifecycle.swift")
        #expect(owner.contains(".task(id: RepositoryContext("))
        #expect(owner.contains(".task(id: ContainerContext("))
        #expect(owner.contains("guard await deferViewUpdate()"))
        #expect(owner.contains("Task.sleep(for: .milliseconds(1))"))
        #expect(owner.contains("return !Task.isCancelled"))
        let rail = try fileText("Astra/Views/WorkspaceRightRailView.swift")
        #expect(rail.contains(".modifier(WorkspaceRailEnvironmentLifecycle("))
        for path in ["Astra/Views/WorkspaceGitSectionView.swift", "Astra/Views/WorkspaceDockerSectionView.swift"] {
            let child = try fileText(path)
            #expect(!child.contains("viewModel.setup("), "Disclosure must not own model setup")
            #expect(!child.contains("viewModel.pauseRefresh()"), "Folding controls must not pause the visible summary")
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

    @Test("Container environment row keeps its title from being squeezed by a long value")
    func containerEnvironmentRowKeepsTitleFromBeingSqueezed() throws {
        let dockerSource = try fileText("Astra/Views/WorkspaceDockerSectionView.swift")
        let rowStart = try #require(dockerSource.range(of: "private var row: some View"))
        let rowEnd = try #require(dockerSource[rowStart.upperBound...].range(of: "RailMenuButton("))
        let titleSource = String(dockerSource[rowStart.lowerBound..<rowEnd.lowerBound])

        // The title is sized first and at its own width; only the filler
        // between it and the value menu may shrink, so a long value gives way.
        #expect(titleSource.contains("Text(presentation.title)"))
        #expect(titleSource.contains(".fixedSize()"))
        #expect(titleSource.contains(".layoutPriority(1)"))
        #expect(titleSource.contains(".layoutPriority(-1)"))
        #expect(!titleSource.contains("RailCountBadge"))
    }

    private func fileText(_ path: String) throws -> String {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }
}
