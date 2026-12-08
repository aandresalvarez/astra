import Darwin
import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// End-to-end main-thread CPU cost, including SwiftData insert/save work.
/// Disk-backed fixtures refault between actions. Compare with an independent
/// full-history relationship scan on the same store, so the regression gate
/// is portable across developer machines and slower CI runners. Raw timings
/// still include all persistence work. Only from macOS 27, and only for the
/// operations that attach an event, is SwiftData's own cost of doing that
/// subtracted; see `bareInsertCost`.
@Suite("Long-chat main-actor cost stays bounded", .serialized)
@MainActor
struct TaskMainActorScalingGateTests {
    /// A tenfold history increase, spanning the user's 2,700-event case.
    static let smallHistory = 500
    static let largeHistory = 5_000
    /// `SCALING_GATE_REPETITIONS` lengthens the run so a profiler can attach.
    static let repetitions = max(1, Int(ProcessInfo.processInfo.environment["SCALING_GATE_REPETITIONS"] ?? "") ?? 5)

    enum Budget {
        // Each interactive operation must cost less than half of one legacy
        // traversal, both in total CPU and in growth as history increases.
        // Adding even one such traversal therefore fails on any machine, bar
        // the placement described at `bareInsertCost`.
        static let interactiveScanFraction = 0.5
        // Launch copies every event a launch rule can read, including agent
        // metadata, and leaves out the stream records. It may scale linearly,
        // but bulk fetching must remain cheaper than faulting every event
        // through the relationship individually.
        static let launchScanFraction = 0.75
        // macOS 27 answers a relationship scan with one query, over four times
        // cheaper than faulting each row, while these two operations got no
        // cheaper: locally the context refresh cost 0.45 to 0.51 scans and the
        // launch copy 2.19 to 2.40. One added scan took them to at least 1.45
        // and 3.23, so it still fails.
        static let oneQueryContextRefreshScanFraction = 0.75
        static let oneQueryLaunchScanFraction = 2.8
    }

    @Test("Send, append, view, context, permission reads and complete launch copy stay within their budgets")
    func operationsStayWithinBudget() async throws {
        let small = try await measure(eventCount: Self.smallHistory)
        let large = try await measure(eventCount: Self.largeHistory)
        print("[main-actor-scaling] events=\(Self.smallHistory) \(small.summary)")
        print("[main-actor-scaling] events=\(Self.largeHistory) \(large.summary)")
        let scanGrowth = large.legacyScanMilliseconds - small.legacyScanMilliseconds
        try #require(small.legacyScanMilliseconds > 0)
        try #require(scanGrowth > 0, "The independent control must exercise history-wide work")
        for operation in Operation.allCases {
            let smallCost = try #require(small.chargedMilliseconds(for: operation))
            let largeCost = try #require(large.chargedMilliseconds(for: operation))
            let fraction = operation.scanFraction
            #expect(largeCost - smallCost <= scanGrowth * fraction,
                    "\(operation.rawValue): grew from \(format(smallCost)) to \(format(largeCost)) ms; full scan grew by \(format(scanGrowth)) ms")
            #expect(largeCost <= large.legacyScanMilliseconds * fraction,
                    "\(operation.rawValue): \(format(largeCost)) ms including persistence; full scan \(format(large.legacyScanMilliseconds)) ms")
        }
    }

    // MARK: - Operations

    enum Operation: String, CaseIterable {
        /// `TaskMainView.sendConversationMessage` on a finished task.
        case send
        /// One durable event, as a streaming run records it, plus the task
        /// view's decision-outcome refresh that the new revision triggers.
        case appendEvent = "append_event"
        /// What the task view and the right rail's Git section evaluate when
        /// the task changes: the decision dock and the worktree scope label.
        case viewUpdate = "view_update"
        case launchSnapshot = "launch_snapshot"
        case contextRefresh = "context_refresh"
        case permissionGrants = "permission_grants"

        /// The share of one history scan this operation may cost.
        var scanFraction: Double {
            if #available(macOS 27, *) {
                if self == .contextRefresh { return Budget.oneQueryContextRefreshScanFraction }
                if self == .launchSnapshot { return Budget.oneQueryLaunchScanFraction }
            }
            return self == .launchSnapshot ? Budget.launchScanFraction : Budget.interactiveScanFraction
        }

        var attachesAnEvent: Bool { self == .send || self == .appendEvent }
    }

    struct Measurement {
        var rawMilliseconds: [Operation: Double] = [:]
        var legacyScanMilliseconds = 0.0
        var bareInsertMilliseconds = 0.0

        /// What is held against the budget: from macOS 27, an operation that
        /// attaches an event is charged for what it costs beyond `bareInsertCost`.
        func chargedMilliseconds(for operation: Operation) -> Double? {
            guard let raw = rawMilliseconds[operation] else { return nil }
            if #available(macOS 27, *), operation.attachesAnEvent { return raw - bareInsertMilliseconds }
            return raw
        }

        var summary: String {
            Operation.allCases.map {
                "\($0.rawValue)_ms=\(format(rawMilliseconds[$0] ?? 0))"
            }.joined(separator: " ")
                + " legacy_scan_ms=\(format(legacyScanMilliseconds))"
                + " bare_insert_ms=\(format(bareInsertMilliseconds))"
        }
    }

    private func measure(eventCount: Int) async throws -> Measurement {
        let fixture = try Fixture(eventCount: eventCount)
        defer { fixture.cleanup() }
        let context = fixture.container.mainContext
        context.autosaveEnabled = false
        let task = try #require(try fixture.task(in: context))
        let queue = TaskQueue(poolSize: 0)
        let gitViewModel = WorkspaceGitViewModel()
        gitViewModel.setup(for: try #require(task.workspace), selectedTask: task)
        defer { gitViewModel.pauseRefresh() }
        var samples: [Operation: [Double]] = [:]
        var legacyScanSamples: [Double] = []
        var bareInsertSamples: [Double] = []
        for repetition in 0..<Self.repetitions {
            // Production refaults the event relationship after every save, so
            // every operation starts from a store-backed task, never from rows
            // a previous repetition already materialized.
            try context.save()
            var submitted = false
            samples[.send, default: []].append(cpuMilliseconds {
                let result = TaskConversationContinuationService.continueConversation(
                    message: "Follow-up \(repetition): refine the report",
                    attachmentPaths: [],
                    task: task,
                    policyLevel: .review,
                    source: "scaling_gate",
                    traceID: "scaling-gate",
                    taskQueue: queue,
                    modelContext: context
                )
                if case .success = result { submitted = true }
            })
            #expect(submitted, "A fast rejection is not a successful send")
            await Task.yield()

            try context.save()
            var saved = false
            samples[.appendEvent, default: []].append(cpuMilliseconds {
                let event = TaskEvent(task: task, eventType: TaskEventTypes.Tool.use, payload: "Read README.md")
                TaskEventInsertionService.insert(event, into: context)
                do { try context.save(); saved = true } catch { saved = false }
                _ = decisionOutcomes(for: task, fixture: fixture, in: context)
            })
            #expect(saved)
            await Task.yield()

            try context.save()
            samples[.viewUpdate, default: []].append(cpuMilliseconds {
                _ = decisionOutcomes(for: task, fixture: fixture, in: context)
                _ = TaskRuntimePermissionState.build(task: task)
                _ = gitViewModel.activeSelectionScopeLabel
                _ = gitViewModel.unavailableWorktreePath
            })
            await Task.yield()

            try context.save()
            let launch = AgentTaskLaunchSnapshot(task: task)
            samples[.launchSnapshot, default: []].append(cpuMilliseconds {
                let copy = TaskExecutionLaunchSnapshotApplicator.detachedTask(launch, from: task)
                // Every request and reply, and none of the stream records.
                #expect(copy.events.count >= eventCount / Fixture.eventsPerRun * 2)
                #expect(!copy.events.contains { DetachedLaunchHistory.isStreamRecord($0.type) })
            })
            await Task.yield()

            try context.save()
            samples[.contextRefresh, default: []].append(cpuMilliseconds {
                TaskContextStateManager.refresh(task: task)
            })
            await Task.yield()

            try context.save()
            samples[.permissionGrants, default: []].append(cpuMilliseconds {
                _ = TaskRuntimePermissionGrants.approvedGrants(for: task, runtime: .claudeCode)
                _ = TaskRuntimePermissionGrants.approvedCredentialLabels(for: task, runtime: .codexCLI)
            })
            await Task.yield()

            legacyScanSamples.append(try legacyScanCost(fixture: fixture, eventCount: eventCount))
            await Task.yield()
            bareInsertSamples.append(try bareInsertCost(fixture: fixture))
            await Task.yield()
        }
        var measurement = Measurement()
        measurement.legacyScanMilliseconds = median(legacyScanSamples)
        measurement.bareInsertMilliseconds = median(bareInsertSamples)
        for (operation, values) in samples {
            measurement.rawMilliseconds[operation] = median(values)
        }
        return measurement
    }

    private func legacyScanCost(fixture: Fixture, eventCount: Int) throws -> Double {
        // A separate context on the same store prevents an operation that
        // regresses to a full scan from warming the control's relationship.
        let context = ModelContext(fixture.container)
        context.autosaveEnabled = false
        let task = try #require(try fixture.task(in: context))
        let owner = task.persistentModelID
        let userMessage = TaskEventTypes.Conversation.userMessage.rawValue
        var userMessageCount = 0
        let cost = cpuMilliseconds {
            // Keep this independent of TaskHistoryRead and of `task.events`:
            // it represents the removed read path and must not inherit their
            // optimizations. Until schema V22 the task stored its events as a
            // relationship, which SwiftData loaded with one query from macOS
            // 27 and by faulting each row on its own before. Do the same.
            if #available(macOS 27, *) {
                let rows = (try? context.fetch(FetchDescriptor(predicate: TaskOwnerPredicate.events(ownedBy: owner)))) ?? []
                userMessageCount = rows.filter { $0.type == userMessage }.count
            } else {
                let ids = (try? context.fetchIdentifiers(FetchDescriptor<TaskEvent>(
                    predicate: #Predicate { $0.task?.persistentModelID == owner }))) ?? []
                userMessageCount = ids.compactMap { context.model(for: $0) as? TaskEvent }
                    .filter { $0.type == userMessage }.count
            }
        }
        #expect(userMessageCount >= eventCount / Fixture.eventsPerRun)
        return cost
    }

    /// Attaching one event to the task and saving it, with no ASTRA code.
    /// SwiftData loads the task's relationship to do that, which on macOS 27
    /// alone costs more than half the one-query scan, so no send or append
    /// could fit the budget without subtracting it.
    ///
    /// One blind spot on macOS 27: a scan placed before the attach does that
    /// load early, and the attach does not repeat it. Injected there it added
    /// under 10 ms against a 70 ms scan and passed. After the attach it cost a
    /// whole scan and failed. Before macOS 27 the attach does not load the
    /// history (CI's `send` costs a fifth of a scan), so either place counts.
    private func bareInsertCost(fixture: Fixture) throws -> Double {
        let context = ModelContext(fixture.container)
        context.autosaveEnabled = false
        let task = try #require(try fixture.task(in: context))
        return try cpuMilliseconds {
            context.insert(TaskEvent(task: task, eventType: TaskEventTypes.Tool.use, payload: "Read README.md"))
            try context.save()
        }
    }

    private func decisionOutcomes(for task: AgentTask, fixture: Fixture, in context: ModelContext) -> TaskDecisionOutcomeCache {
        TaskDecisionOutcomeResolver.outcomes(
            task: task,
            latestRun: fixture.latestRun,
            windowEvents: fixture.windowEvents,
            decisionArtifactPaths: [],
            modelContext: context
        )
    }

    // MARK: - Fixture

    /// A finished task shaped like the production one: a pinned worktree, a
    /// policy selection, and runs of one user message, tool traffic, and an
    /// answer each, with an occasional connector proposal. On disk, because
    /// faulting rows back in from the store is the cost under test.
    struct Fixture {
        static let eventsPerRun = 50

        let root: URL
        let container: ModelContainer
        let taskID: UUID
        let latestRun: TaskDecisionOutcomeResolver.LatestRun
        let windowEvents: [TaskOutcomeEventRecord]

        @MainActor
        init(eventCount: Int) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("main-actor-scaling-\(UUID().uuidString)", isDirectory: true)
            let workspacePath = root.appendingPathComponent("workspace", isDirectory: true)
            let worktreePath = root.appendingPathComponent("worktree", isDirectory: true)
            try FileManager.default.createDirectory(at: workspacePath, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: worktreePath, withIntermediateDirectories: true)
            let storeURL = root.appendingPathComponent("scaling.store")

            var seeded: (taskID: UUID, latestRun: TaskDecisionOutcomeResolver.LatestRun, window: [TaskOutcomeEventRecord])
            do {
                let seedContainer = try ModelContainer(
                    for: ASTRASchema.current,
                    migrationPlan: ASTRAMigrationPlan.self,
                    configurations: [ModelConfiguration(url: storeURL)]
                )
                let context = ModelContext(seedContainer)
                context.autosaveEnabled = false
                seeded = try Self.seed(
                    eventCount: eventCount,
                    workspacePath: workspacePath.path,
                    worktreePath: worktreePath.path,
                    into: context
                )
                retainedSeedContainers.append(seedContainer)
            }
            // A second container on the same file: nothing the seed
            // materialized is cached, so the measured context faults from disk.
            container = try ModelContainer(
                for: ASTRASchema.current,
                migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(url: storeURL)]
            )
            retainedSeedContainers.append(container)
            taskID = seeded.taskID
            latestRun = seeded.latestRun
            windowEvents = seeded.window
        }

        @MainActor
        func task(in context: ModelContext) throws -> AgentTask? {
            let id = taskID
            var descriptor = FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            return try context.fetch(descriptor).first
        }

        /// The store stays: the queue and the Git view model this fixture
        /// served may still touch it after the test returns, and removing it
        /// under them only turns their reads into I/O errors.
        func cleanup() {}

        private static func seed(
            eventCount: Int,
            workspacePath: String,
            worktreePath: String,
            into context: ModelContext
        ) throws -> (UUID, TaskDecisionOutcomeResolver.LatestRun, [TaskOutcomeEventRecord]) {
            let workspace = Workspace(name: "Scaling", primaryPath: workspacePath)
            context.insert(workspace)
            let task = AgentTask(title: "Long task", goal: "Analyse the cohort and keep the report current", workspace: workspace)
            task.status = .completed
            task.executionRootPath = worktreePath
            context.insert(task)

            var clock = Date(timeIntervalSince1970: 1_700_000_000)
            func tick() -> Date {
                clock = clock.addingTimeInterval(1)
                return clock
            }
            func record(_ type: String, _ payload: String, run: TaskRun? = nil) -> TaskEvent {
                let event = TaskEvent(task: task, type: type, payload: payload, run: run)
                event.timestamp = tick()
                context.insert(event)
                return event
            }

            let prepared = TaskWorktreePayload(
                repositoryPath: workspacePath,
                worktreePath: worktreePath,
                branch: "astra/long-task"
            )
            let preparedJSON = String(decoding: try JSONEncoder().encode(prepared), as: UTF8.self)
            _ = record(TaskEventTypes.Task.worktreePrepared.rawValue, preparedJSON)
            _ = record(TaskPolicyStore.selectedPolicyEventType, #"{"level":"review","source":"seed","selectedAt":0}"#)

            let toolResult = String(repeating: "result line with some realistic width to it\n", count: 24)
            let answer = String(repeating: "The cohort summary is unchanged except for the refined counts. ", count: 16)
            let runCount = max(1, eventCount / eventsPerRun)
            var latest: TaskRun?
            var window: [TaskOutcomeEventRecord] = []
            for index in 0..<runCount {
                let run = TaskRun(task: task)
                run.startedAt = tick()
                context.insert(run)
                var runEvents: [TaskEvent] = []
                runEvents.append(record(TaskEventTypes.Conversation.userMessage.rawValue, "Follow-up \(index): refine the report", run: run))
                for call in 0..<((eventsPerRun - 2) / 2) {
                    runEvents.append(record(TaskEventTypes.Tool.use.rawValue, #"{"tool":"Read","input":{"file_path":"notes/\#(call).md"}}"#, run: run))
                    runEvents.append(record(TaskEventTypes.Tool.result.rawValue, toolResult, run: run))
                }
                runEvents.append(record(TaskEventTypes.Conversation.agentResponse.rawValue, answer, run: run))
                run.status = .completed
                run.stopReason = TaskRunStopReason.completed.rawValue
                run.completedAt = tick()
                latest = run
                if index == runCount - 1 {
                    window = runEvents.map {
                        TaskOutcomeEventRecord(id: $0.id, runID: run.id, type: $0.type, payload: $0.payload, timestamp: $0.timestamp)
                    }
                }
                if index.isMultiple(of: 500) {
                    try context.save()
                }
            }
            task.updatedAt = tick()
            try context.save()
            let run = try #require(latest)
            return (task.id, .init(id: run.id, startedAt: run.startedAt), window)
        }
    }
}

/// Containers are kept alive for the life of the test process: a container
/// torn down under live model objects traps in an unrelated later suite.
@MainActor private var retainedSeedContainers: [ModelContainer] = []

/// CPU time the calling thread spends in `body`. The suite is main-actor
/// isolated, so this is the main thread's own work, whatever else the
/// machine is doing.
@MainActor
private func cpuMilliseconds(_ body: () throws -> Void) rethrows -> Double {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    try body()
    let end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    return Double(end - start) / 1_000_000
}

private func median(_ values: [Double]) -> Double {
    values.sorted()[values.count / 2]
}

private func format(_ value: Double) -> String {
    String(format: "%.2f", value)
}
