import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRA
import ASTRACore

extension HeadlessChatScenarioTests {
    @Test("Provider auth classification survives the durable run-to-feedback path")
    func providerAuthClassificationReachesFeedback() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let copilotPath = try harness.writeExecutable(
            named: "copilot",
            script: Self.copilotScript(body: """
            printf '%s\n' 'Error: authentication failed; login required' >&2
            exit 1
            """)
        )
        let task = harness.makeTask(runtime: .copilotCLI, goal: "Task that needs login", model: "gpt-5")
        let worker = harness.makeWorker(runtime: .copilotCLI, executablePath: copilotPath)

        _ = await harness.execute(task: task, worker: worker)

        let run = try #require(task.runs.first)
        #expect(run.status == .failed)
        #expect(run.stopReason == AgentRuntimeFailureCategory.authenticationFailed.rawValue)
        let report = FeedbackTaskFailureReportContextBuilder.make(
            runtimeID: run.runtimeID,
            providerVersion: run.providerVersion,
            status: run.status,
            exitCode: run.exitCode,
            stopReason: run.stopReason
        )
        #expect(report.runtimeEvidence?.failureCategory == "unauthenticated")
        #expect(report.prefill.actualResult == "The run could not authenticate with the selected provider or connector.")
        let snapshot = try #require(RuntimeFeedbackSnapshotBuilder().build(from: report.runtimeEvidence))
        #expect(snapshot.failureCategory == .unauthenticated)
        #expect(snapshot.stopReason == AgentRuntimeFailureCategory.authenticationFailed.rawValue)
    }

    @Test("Missing Codex executable survives the durable run-to-feedback path")
    func missingCodexExecutableReachesFeedback() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let missingPath = harness.rootURL.appendingPathComponent("missing-codex").path
        let task = harness.makeTask(runtime: .codexCLI, goal: "Task that needs Codex", model: "gpt-5")
        task.runtimeExplicitlySelected = true
        let worker = harness.makeWorker(runtime: .codexCLI, executablePath: missingPath)

        _ = await harness.execute(task: task, worker: worker)

        let run = try #require(task.runs.first)
        #expect(run.status == .failed)
        #expect(run.stopReason == "missing_codex")
        let report = FeedbackTaskFailureReportContextBuilder.make(
            runtimeID: run.runtimeID,
            providerVersion: run.providerVersion,
            status: run.status,
            exitCode: run.exitCode,
            stopReason: run.stopReason
        )
        #expect(report.runtimeEvidence?.executableFound == false)
        let snapshot = try #require(RuntimeFeedbackSnapshotBuilder().build(from: report.runtimeEvidence))
        #expect(snapshot.runtimeID == .codexCLI)
        #expect(snapshot.executableFound == false)
        #expect(snapshot.failureCategory == .missing)
        #expect(snapshot.unavailableReason == .unavailable)
    }

    @Test("Copilot process crash sets failed status and records error event")
    func copilotProcessCrashSetsFailedStatus() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let copilotPath = try harness.writeExecutable(
            named: "copilot",
            script: Self.copilotScript(body: """
            printf '%s\\n' '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Partial output before crash"}}'
            exit 42
            """)
        )

        let task = harness.makeTask(runtime: .copilotCLI, goal: "Task that crashes", model: "gpt-5")
        let worker = harness.makeWorker(runtime: .copilotCLI, executablePath: copilotPath)

        _ = await harness.execute(task: task, worker: worker)

        let run = try #require(task.runs.first)
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "failed")
        #expect(!worker.isRunning)
        #expect(task.events.contains { $0.type == "error" && $0.payload.contains("42") })
    }

    @Test("Claude process crash sets failed status and records error event")
    func claudeProcessCrashSetsFailedStatus() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let claudePath = try harness.writeExecutable(
            named: "claude",
            script: Self.claudeScript(body: """
            printf '%s\\n' '{"type":"system","subtype":"init","session_id":"session-crash","model":"claude-sonnet-4-6"}'
            exit 1
            """)
        )

        let task = harness.makeTask(runtime: .claudeCode, goal: "Task that crashes", model: "claude-sonnet-4-6")
        let worker = harness.makeWorker(runtime: .claudeCode, executablePath: claudePath)

        _ = await harness.execute(task: task, worker: worker)

        let run = try #require(task.runs.first)
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "failed")
        #expect(!worker.isRunning)
        #expect(task.events.contains { $0.type == "error" })
    }

    @Test("Antigravity process crash sets failed status and records error event")
    func antigravityProcessCrashSetsFailedStatus() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let antigravityPath = try harness.writeExecutable(
            named: "agy",
            script: """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              printf '%s\\n' '1.0.3'
              exit 0
            fi
            printf '%s\\n' 'Partial output'
            exit 137
            """
        )

        let task = harness.makeTask(
            runtime: .antigravityCLI,
            goal: "Task that crashes",
            model: "Gemini 3.5 Flash"
        )
        let worker = harness.makeWorker(runtime: .antigravityCLI, executablePath: antigravityPath)

        _ = await harness.execute(task: task, worker: worker)

        let run = try #require(task.runs.first)
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "failed")
        #expect(!worker.isRunning)
        #expect(task.events.contains { $0.type == "error" && $0.payload.contains("137") })
    }

    /// agy's own print timeout exits 0 with partial output. Before, that was a
    /// completed turn: prod task 7900335C recorded twelve of them.
    @Test("Antigravity cutting its own turn short is not recorded as completed")
    func antigravityPrintTimeoutIsNotACompletedTurn() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let antigravityPath = try harness.writeExecutable(
            named: "agy",
            script: """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              printf '%s\\n' '1.0.3'
              exit 0
            fi
            printf '%s\\n' 'Partial findings so far'
            printf '%s\\n' '[agy] print timeout after 10m0s with turn in progress; returning partial output' >&2
            printf '%s\\n' 'terminating 1 background task(s) on exit' >&2
            exit 0
            """
        )

        let task = harness.makeTask(
            runtime: .antigravityCLI,
            goal: "Task that outlives agy's own limit",
            model: "Gemini 3.5 Flash"
        )
        let worker = harness.makeWorker(runtime: .antigravityCLI, executablePath: antigravityPath)

        _ = await harness.execute(task: task, worker: worker)

        let run = try #require(task.runs.first)
        #expect(run.status == .failed)
        #expect(run.stopReason == TaskRunStopReason.providerTurnTimeLimitReached.rawValue)
        #expect(task.status == .failed)
        #expect(!worker.isRunning)
        #expect(task.events.contains {
            $0.type == "error" && $0.payload.contains("print time limit")
                && $0.payload.contains("terminated 1 background task(s)")
        })
    }

    /// Copilot emits a real `agent_message_chunk` before it hangs, so this is a
    /// provider that produced work and then stopped advancing — the semantic
    /// branch, not a bare idle timeout. It used to be reported as the latter
    /// only because the two deadlines coincide at a 2-second idle timeout
    /// (`noSemanticProgressTimeoutSeconds` is `min(idleTimeout, 180)`) and the
    /// semantic branch's precedence rule excluded exactly that case. The kill is
    /// also one escalation later now: the first breach buys an extension.
    @Test("Copilot idle timeout kills process and records a semantic stall")
    func copilotIdleTimeoutKillsProcess() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let launchMarker = harness.rootURL.appendingPathComponent("copilot-timeout-launched")
        let copilotPath = try harness.writeExecutable(
            named: "copilot",
            script: Self.copilotScript(body: """
            printf 'launched\\n' > '\(launchMarker.path)'
            printf '%s\\n' '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Started"}}'
            sleep 60
            exit 0
            """)
        )

        let task = harness.makeTask(runtime: .copilotCLI, goal: "Task that hangs", model: "gpt-5")
        let worker = harness.makeWorker(runtime: .copilotCLI, executablePath: copilotPath)
        worker.timeoutSeconds = 2

        _ = await harness.execute(task: task, worker: worker)

        let run = try #require(task.runs.first)
        #expect(FileManager.default.fileExists(atPath: launchMarker.path))
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "provider_semantic_progress_stalled")
        #expect(!worker.isRunning)
        #expect(task.events.contains {
            $0.type == "error" && $0.payload.contains("stopped advancing the task")
        })
    }

    @Test("Claude idle timeout kills process and records failed status")
    func claudeIdleTimeoutKillsProcess() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let launchMarker = harness.rootURL.appendingPathComponent("claude-timeout-launched")
        let claudePath = try harness.writeExecutable(
            named: "claude",
            script: Self.claudeScript(body: """
            printf 'launched\\n' > \(Self.shQuoteSandboxPath(launchMarker.path))
            printf '%s\\n' '{"type":"system","subtype":"init","session_id":"session-timeout","model":"claude-sonnet-4-6"}'
            sleep 60
            exit 0
            """)
        )

        let task = harness.makeTask(runtime: .claudeCode, goal: "Task that hangs", model: "claude-sonnet-4-6")
        let worker = harness.makeWorker(runtime: .claudeCode, executablePath: claudePath)
        worker.timeoutSeconds = 2

        let executeTask = Task { @MainActor in
            await harness.execute(task: task, worker: worker)
        }

        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if FileManager.default.fileExists(atPath: launchMarker.path) { break }
        }
        #expect(FileManager.default.fileExists(atPath: launchMarker.path), "Process should have launched")

        _ = await executeTask.value

        let run = try #require(task.runs.first)
        #expect(FileManager.default.fileExists(atPath: launchMarker.path))
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        // Claude's idle timeout is classified as "no semantic progress" by the runtime monitor,
        // which is treated as a terminal runtime stop rather than a raw timeout.
        #expect(run.stopReason == "provider_no_semantic_progress")
        #expect(!worker.isRunning)
        #expect(task.events.contains { $0.type == "error" })
    }

    /// Same shape as the Copilot case: `Started working` is plain-text progress,
    /// so the stall belongs to the semantic branch. Contrast the Claude case
    /// above, where the only thing on the wire is a `system/init` frame —
    /// lifecycle metadata, never semantic progress, so it takes the
    /// metadata-only branch. That branch escalates too: its first breach buys
    /// the same single extension, and its second reports
    /// `provider_no_semantic_progress` rather than a stall after progress.
    @Test("Antigravity idle timeout kills process and records a semantic stall")
    func antigravityIdleTimeoutKillsProcess() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let launchMarker = harness.rootURL.appendingPathComponent("agy-timeout-launched")
        let antigravityPath = try harness.writeExecutable(
            named: "agy",
            script: """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              printf '%s\\n' '1.0.3'
              exit 0
            fi
            printf 'launched\\n' > '\(launchMarker.path)'
            printf '%s\\n' 'Started working'
            sleep 60
            exit 0
            """
        )

        let task = harness.makeTask(
            runtime: .antigravityCLI,
            goal: "Task that hangs",
            model: "Gemini 3.5 Flash"
        )
        let worker = harness.makeWorker(runtime: .antigravityCLI, executablePath: antigravityPath)
        worker.timeoutSeconds = 2

        _ = await harness.execute(task: task, worker: worker)

        let run = try #require(task.runs.first)
        #expect(FileManager.default.fileExists(atPath: launchMarker.path))
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "provider_semantic_progress_stalled")
        #expect(!worker.isRunning)
        #expect(task.events.contains {
            $0.type == "error" && $0.payload.contains("stopped advancing the task")
        })
    }

    // MARK: - Task cancellation mid-run

    // Stop signals the provider's whole group, so the fake's `sleep` can end a
    // moment before its shell does. The shell then went on and printed the line
    // that only a provider nobody stopped may reach. Each fake ends with its
    // `sleep`; one that Stop did not reach sleeps on and prints it.

    @Test("Copilot task cancellation mid-run kills process and sets cancelled status")
    func copilotCancellationMidRun() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let launchMarker = harness.rootURL.appendingPathComponent("copilot-cancel-launched")
        let copilotPath = try harness.writeExecutable(
            named: "copilot",
            script: Self.copilotScript(body: """
            printf 'launched\\n' > '\(launchMarker.path)'
            printf '%s\\n' '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Working..."}}'
            sleep 30 || exit 1
            printf '%s\\n' '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Should never appear"}}'
            exit 0
            """)
        )

        let task = harness.makeTask(runtime: .copilotCLI, goal: "Long running Copilot task", model: "gpt-5")
        let worker = harness.makeWorker(runtime: .copilotCLI, executablePath: copilotPath)

        let executeTask = Task { @MainActor in
            await harness.execute(task: task, worker: worker)
        }

        // Wait for the process to actually start
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if FileManager.default.fileExists(atPath: launchMarker.path) { break }
        }
        #expect(FileManager.default.fileExists(atPath: launchMarker.path), "Process should have launched")

        worker.cancel()
        _ = await executeTask.value

        let run = try #require(task.runs.first)
        #expect(task.status == .cancelled)
        #expect(run.status == .cancelled)
        #expect(run.stopReason == "cancelled")
        #expect(!worker.isRunning)
        #expect(!run.output.contains("Should never appear"))
    }

    @Test("Claude task cancellation mid-run kills process and sets cancelled status")
    func claudeCancellationMidRun() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let launchMarker = harness.rootURL.appendingPathComponent("claude-cancel-launched")
        let claudePath = try harness.writeExecutable(
            named: "claude",
            script: Self.claudeScript(body: """
            printf 'launched\\n' > '\(launchMarker.path)'
            printf '%s\\n' '{"type":"system","subtype":"init","session_id":"session-cancel","model":"claude-sonnet-4-6"}'
            sleep 30 || exit 1
            printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"duration_ms":12,"num_turns":1,"result":"Should never appear","usage":{"input_tokens":3,"output_tokens":5}}'
            exit 0
            """)
        )

        let task = harness.makeTask(runtime: .claudeCode, goal: "Long running Claude task", model: "claude-sonnet-4-6")
        let worker = harness.makeWorker(runtime: .claudeCode, executablePath: claudePath)

        let executeTask = Task { @MainActor in
            await harness.execute(task: task, worker: worker)
        }

        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if FileManager.default.fileExists(atPath: launchMarker.path) { break }
        }
        #expect(FileManager.default.fileExists(atPath: launchMarker.path), "Process should have launched")

        worker.cancel()
        _ = await executeTask.value

        let run = try #require(task.runs.first)
        #expect(task.status == .cancelled)
        #expect(run.status == .cancelled)
        #expect(run.stopReason == "cancelled")
        #expect(!worker.isRunning)
        #expect(!run.output.contains("Should never appear"))
    }

    @Test("Antigravity task cancellation mid-run kills process and sets cancelled status")
    func antigravityCancellationMidRun() async throws {
        let harness = try HeadlessChatHarness()
        defer { harness.cleanup() }

        let launchMarker = harness.rootURL.appendingPathComponent("agy-cancel-launched")
        let antigravityPath = try harness.writeExecutable(
            named: "agy",
            script: """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              printf '%s\\n' '1.0.3'
              exit 0
            fi
            printf 'launched\\n' > '\(launchMarker.path)'
            printf '%s\\n' 'Working on it...'
            sleep 30 || exit 1
            printf '%s\\n' 'Should never appear'
            exit 0
            """
        )

        let task = harness.makeTask(
            runtime: .antigravityCLI,
            goal: "Long running Antigravity task",
            model: "Gemini 3.5 Flash"
        )
        let worker = harness.makeWorker(runtime: .antigravityCLI, executablePath: antigravityPath)

        let executeTask = Task { @MainActor in
            await harness.execute(task: task, worker: worker)
        }

        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if FileManager.default.fileExists(atPath: launchMarker.path) { break }
        }
        #expect(FileManager.default.fileExists(atPath: launchMarker.path), "Process should have launched")

        worker.cancel()
        _ = await executeTask.value

        let run = try #require(task.runs.first)
        #expect(task.status == .cancelled)
        #expect(run.status == .cancelled)
        #expect(run.stopReason == "cancelled")
        #expect(!worker.isRunning)
        #expect(!run.output.contains("Should never appear"))
    }
}
