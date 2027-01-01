import Testing
import Foundation
import SwiftUI
import SwiftData
import ASTRAModels
@testable import ASTRA
import ASTRACore

/// Stress tests for UI state owners under rapid, adversarial sequences:
/// snapshot-refresh storms and task switching on `TaskThreadViewModel`,
/// settle/toggle races of the workspace bar, scroll-recovery
/// watchdog floods, scene-selection churn, and App Studio stale-turn
/// invalidation. All fixtures are headless;
/// every suite that persists uses a throwaway `UserDefaults` suite.
///
/// Opt-in: runs only with `RUN_UI_STRESS=1` (see `uiStressSuitesEnabled`).
@MainActor
@Suite(
    "UI stress: state churn",
    .enabled(if: uiStressSuitesEnabled, "Set RUN_UI_STRESS=1 to run the UI stress suites")
)
struct UIStressStateChurnTests {
    // MARK: - Helpers

    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    /// Polls a MainActor condition without blocking the actor, so debounce
    /// timers and detached workers can make progress while we wait.
    @discardableResult
    private func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    private func scratchDefaults(_ name: String = #function) throws -> UserDefaults {
        let suiteName = "ui-stress-\(name)-\(UUID().uuidString)"
        // Fail fast rather than fall back to .standard: a fallback would
        // silently write stress-test state into the real defaults domain.
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    // MARK: - TaskThreadViewModel refresh storms

    @Test("200-burst refresh storm coalesces into a handful of builds without losing the final state")
    func refreshStormCoalescesWithoutLosingFinalState() async {
        let task = makeTask(goal: "Storm target", status: .running)
        let run = TaskRun(task: task)
        run.startedAt = Date(timeIntervalSince1970: 1)
        run.status = .running
        task.runs.append(run)

        let viewModel = TaskThreadViewModel(snapshotBuilder: { input, _, _ in
            TaskThreadSnapshot(input: input)
        })
        viewModel.reset(for: task)

        for index in 0..<200 {
            task.events.append(makeEvent(
                task: task,
                type: "user.message",
                payload: "storm message \(index)",
                timestamp: Date(timeIntervalSince1970: Double(100 + index)),
                run: nil
            ))
            task.updatedAt = Date()
            viewModel.requestSnapshotRefresh(for: task)
        }

        // 8 s was enough when the burst only had to clear a 120 ms debounce.
        // `TaskThreadLiveSnapshotPacer` can now hold a live update for up to its
        // 2 s ceiling, and a full `RUN_UI_STRESS=1` run starves main-actor hops
        // for seconds on top of that, so the budget matches the other thread
        // suites. What is being asserted is that the trailing update is never
        // *lost*, not how quickly it lands.
        let settled = await waitUntil(timeout: .seconds(30)) {
            viewModel.snapshot?.sortedEvents.contains { $0.payload == "storm message 199" } ?? false
        }
        #expect(settled, "final storm message must reach the applied snapshot (no lost trailing update)")
        // 200 requests in one burst must collapse into a small number of
        // debounced builds; the exact count varies with timing, the order of
        // magnitude must not.
        #expect(viewModel.snapshotBuildCountForTesting <= 20,
                "expected coalescing, got \(viewModel.snapshotBuildCountForTesting) builds for 200 requests")
        #expect(viewModel.appliedSnapshotTaskID == task.id)
    }

    @Test("interleaved task-switch churn lands on the last task with no stale apply")
    func taskSwitchChurnLandsOnLastTask() async {
        let taskA = makeTask(goal: "Task A goal", status: .running)
        let taskB = makeTask(goal: "Task B goal", status: .running)
        for (offset, task) in [taskA, taskB].enumerated() {
            let run = TaskRun(task: task)
            run.startedAt = Date(timeIntervalSince1970: Double(offset + 1))
            run.status = .running
            task.runs.append(run)
            task.events = (0..<40).map { index in
                makeEvent(
                    task: task,
                    type: "agent.response",
                    payload: "history \(index)",
                    timestamp: Date(timeIntervalSince1970: Double(10 + index)),
                    run: run
                )
            }
        }

        // A deliberately slow builder widens the window in which a stale
        // build could overwrite a newer task's snapshot.
        let viewModel = TaskThreadViewModel(snapshotBuilder: { input, _, _ in
            try? await Task.sleep(for: .milliseconds(8))
            return TaskThreadSnapshot(input: input)
        })

        for cycle in 0..<40 {
            viewModel.reset(for: cycle.isMultiple(of: 2) ? taskA : taskB)
            if cycle.isMultiple(of: 5) {
                await Task.yield()
            }
        }
        viewModel.reset(for: taskB)

        let settled = await waitUntil(timeout: .seconds(8)) {
            viewModel.appliedSnapshotTaskID == taskB.id && viewModel.appliedSnapshotRevision > 0
        }
        #expect(settled, "switch churn must settle on the last task")
        guard case .userMessage(_, let goalText, _) = viewModel.snapshot?.conversationItems.first else {
            Issue.record("expected the goal user message as the first conversation item")
            return
        }
        #expect(goalText == "Task B goal", "a stale build from the abandoned task must never apply")
    }

    // MARK: - Workspace bar churn

    @Test("a seeded storm of changes keeps the width of the bar in step with the window")
    func barOpStormPreservesInvariants() throws {
        let model = SidebarPresentationModel(defaults: try scratchDefaults())
        var rng = SplitMix64(state: 0xA57A_0003)
        var width: CGFloat = 1_500
        var hasPanel = false
        model.setResponsiveWidth(width)

        for step in 0..<3_000 {
            switch rng.next() % 6 {
            case 0:
                width = CGFloat(600 + rng.next() % 1_600)
                model.setResponsiveWidth(width)
            case 1:
                hasPanel.toggle()
                model.setHasRightSidePanel(hasPanel)
            case 2:
                model.toggle()
            case 3:
                model.noteColumnWidth(CGFloat(60 + rng.next() % 440))
            case 4:
                model.proposeCompressedCollapse()
            default:
                model.columnVisibilityBinding().wrappedValue = .detailOnly
            }

            // With room for names the bar shows what the person chose. Without
            // it, names show only after they asked for them in that window.
            if WorkspaceShellLayout.fitsBarNames(windowWidth: width, hasRightSidePanel: hasPanel) {
                #expect(model.isBarNarrow == !model.showsBarNames,
                        "step \(step): width \(width), panel \(hasPanel)")
            }
            #expect(model.columnWidths == (model.isBarNarrow ? .narrowBar : .wideBar))
            #expect(!model.isBarNarrow || model.columnWidthRequest == nil)
            #expect(model.barWidth >= SidebarColumnWidths.wideBar.minimum)
            #expect(model.barWidth <= SidebarColumnWidths.wideBar.maximum)
        }
    }

    @Test("names whose readable-width probe never fires should still recover")
    func revealWithoutProbeShouldEventuallySettle() async throws {
        // The AppKit probe is the fast path, but the fallback watchdog must
        // release the guard when that observation never arrives.
        let model = SidebarPresentationModel(defaults: try scratchDefaults())
        model.setResponsiveWidth(1_500)
        model.toggle()
        #expect(model.isBarNarrow)
        model.toggle()
        #expect(!model.isBarNarrow)
        #expect(model.isSettling)
        model.noteColumnWidth(280)

        // A squeeze is layout feedback while the guard is armed.
        model.proposeCompressedCollapse()
        #expect(!model.isBarNarrow)

        let recovered = await waitUntil(timeout: .seconds(5)) { !model.isSettling }
        #expect(recovered, "the settle guard should release on its own when the probe never reports")
        model.proposeCompressedCollapse()
        #expect(model.isBarNarrow, "after settling, a squeezed column loses its names again")
    }

    @Test("rapid toggle bursts leave the choice, what is stored, and the bar coherent")
    func rapidToggleBurstsStayCoherent() throws {
        let defaults = try scratchDefaults()
        let model = SidebarPresentationModel(defaults: defaults)
        model.setResponsiveWidth(1_600)

        let initiallyShown = model.showsBarNames
        for _ in 0..<50 {
            model.toggle()
        }
        // An even number of flips must return exactly to the initial choice.
        #expect(model.showsBarNames == initiallyShown)
        #expect(model.isBarNarrow == !initiallyShown)
        #expect(defaults.object(forKey: "workspaceBarShowsNames") as? Bool == initiallyShown)

        model.toggle()
        #expect(model.showsBarNames == !initiallyShown)
        #expect(model.isBarNarrow == initiallyShown)
        model.noteReadableSplitSubviewWidth(SidebarColumnWidths.wideBar.ideal)
        #expect(!model.isSettling)
    }

    // MARK: - Scroll-recovery watchdog floods

    @Test("alternating parked/healthy floods never fire a recovery")
    func watchdogAlternatingFloodNeverFires() async {
        let watchdog = ChatScrollRecoveryWatchdog(settleNanoseconds: 5_000_000)
        var recoveries = 0
        for index in 0..<300 {
            watchdog.sentinelDidUpdate(bottomMinY: index.isMultiple(of: 2) ? -60 : 240) { _ in
                recoveries += 1
            }
        }
        watchdog.sentinelDidUpdate(bottomMinY: 240) { _ in recoveries += 1 }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(recoveries == 0, "a sentinel that recovers on its own must never trigger recovery")
    }

    @Test("a genuinely stuck park fires exactly once despite 500 armed timers")
    func watchdogStuckParkFiresExactlyOnce() async {
        let watchdog = ChatScrollRecoveryWatchdog(settleNanoseconds: 5_000_000)
        var recoveries = 0
        for _ in 0..<500 {
            watchdog.sentinelDidUpdate(bottomMinY: -80) { _ in recoveries += 1 }
        }
        let fired = await waitUntil(timeout: .seconds(2)) { recoveries >= 1 }
        #expect(fired, "a stuck park must eventually recover")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(recoveries == 1, "token guard must collapse 500 armed timers into one recovery")
    }

    // MARK: - Scene selection churn

    @Test("seeded scene-selection churn keeps surfaces mutually exclusive")
    func sceneSelectionChurnKeepsSurfacesExclusive() {
        let workspaceA = makeWorkspace(name: "Alpha")
        let workspaceB = makeWorkspace(name: "Beta")
        let tasks = [
            makeTask(title: "T1", workspace: workspaceA),
            makeTask(title: "T2", workspace: workspaceA),
            makeTask(title: "T3", workspace: workspaceB)
        ]
        let model = SceneSelectionModel()
        var rng = SplitMix64(state: 0xA57A_0005)

        for step in 0..<5_000 {
            switch rng.next() % 7 {
            case 0: model.openTask(tasks[Int(rng.next() % 3)])
            case 1: model.openWorkspace(rng.next() % 2 == 0 ? workspaceA : workspaceB)
            case 2: model.composeTask(workspace: rng.next() % 2 == 0 ? workspaceA : nil)
            case 3: model.composeApp(workspace: rng.next() % 2 == 0 ? workspaceB : nil)
            case 4: model.clear()
            case 5: model.clearWorkspaceAppSurface()
            default: model.openTask(nil)
            }

            if model.selectedTask != nil {
                #expect(!model.isComposingTask, "step \(step): task selection and task composer overlap")
                #expect(!model.isComposingWorkspaceApp, "step \(step): task selection and app composer overlap")
                #expect(model.selectedWorkspaceApp == nil, "step \(step): task and app surfaces overlap")
            }
            #expect(!(model.isComposingTask && model.isComposingWorkspaceApp),
                    "step \(step): both composers active")
            if let task = model.selectedTask, let workspace = task.workspace {
                #expect(model.selectedWorkspace === workspace,
                        "step \(step): task selection must adopt the task's workspace")
            }
        }
    }

    // MARK: - App Studio stale-turn invalidation

    private final class StudioJournalSpy: WorkspaceAppStudioJournalStoring {
        private(set) var saveCount = 0
        func load(appID: String, workspacePath: String) -> WorkspaceAppStudioJournal {
            WorkspaceAppStudioJournal()
        }
        func save(_ journal: WorkspaceAppStudioJournal, appID: String, workspacePath: String) {
            saveCount += 1
        }
    }

    private static let studioNoVerify: WorkspaceAppStudioVerify = { _, _, _, _ in
        WorkspaceAppStudioVerification(status: .notApplicable, headline: "", detail: "", autoExercise: nil, scenario: nil)
    }

    private static func studioResult(summary: String) -> WorkspaceAppStudioGenerationResult {
        let manifest = WorkspaceAppStudioBuilder.baseManifest(intent: "Build a tracker app.")
        return WorkspaceAppStudioGenerationResult(
            manifest: manifest,
            validationReport: WorkspaceAppManifestValidator.validate(manifest),
            accepted: true,
            origin: .model,
            attemptCount: 1,
            providerFailure: nil,
            summary: summary
        )
    }

    private func submitStudioTurn(
        _ session: WorkspaceAppStudioSession,
        _ text: String,
        _ workspace: Workspace
    ) async {
        await session.submit(
            text,
            workspace: workspace,
            runtimeID: TaskExecutionDefaults.runtime.rawValue,
            model: TaskExecutionDefaults.model,
            availableProviders: []
        )
    }

    @Test("a reset mid-generation discards the stale turn and accepts the next one")
    func studioResetMidGenerationDiscardsStaleTurn() async {
        let workspace = makeWorkspace(name: "Studio")
        let session = WorkspaceAppStudioSession(
            generate: { intent, _, _, _, _, _, _, _ in
                if intent.contains("SLOW") {
                    try? await Task.sleep(for: .milliseconds(250))
                    return Self.studioResult(summary: "STALE-TURN-SUMMARY")
                }
                return Self.studioResult(summary: "FRESH-TURN-SUMMARY")
            },
            verify: Self.studioNoVerify,
            journalStore: StudioJournalSpy()
        )
        session.reset(for: workspace)

        let slowTurn = Task { await self.submitStudioTurn(session, "SLOW build a tracker", workspace) }
        let started = await waitUntil(timeout: .seconds(2)) { session.isGenerating }
        #expect(started, "slow turn must enter its generating window")

        session.reset(for: workspace)
        let idleAfterReset = await waitUntil(timeout: .seconds(2)) { !session.isGenerating }
        #expect(idleAfterReset, "reset mid-generation must not strand isGenerating")

        await submitStudioTurn(session, "build the fresh tracker", workspace)
        _ = await slowTurn.value

        let texts = session.messages.map(\.text)
        #expect(texts.contains { $0.contains("FRESH-TURN-SUMMARY") },
                "the post-reset turn must land")
        #expect(!texts.contains { $0.contains("STALE-TURN-SUMMARY") },
                "the abandoned turn must never write into the new conversation")
        #expect(!session.isGenerating)
    }

    @Test("30 rapid submit/reset cycles never wedge the studio session")
    func studioRapidCyclesNeverWedge() async {
        let workspace = makeWorkspace(name: "Studio churn")
        let session = WorkspaceAppStudioSession(
            generate: { _, _, _, _, _, _, _, _ in
                try? await Task.sleep(for: .milliseconds(5))
                return Self.studioResult(summary: "CYCLE-SUMMARY")
            },
            verify: Self.studioNoVerify,
            journalStore: StudioJournalSpy()
        )

        for cycle in 0..<30 {
            session.reset(for: workspace)
            let turn = Task { await self.submitStudioTurn(session, "cycle \(cycle)", workspace) }
            if cycle.isMultiple(of: 3) {
                session.cancelGeneration()
            }
            _ = await turn.value
        }

        let idle = await waitUntil(timeout: .seconds(4)) { !session.isGenerating && !session.isVerifying }
        #expect(idle, "session must always return to idle after churn")
    }
}
