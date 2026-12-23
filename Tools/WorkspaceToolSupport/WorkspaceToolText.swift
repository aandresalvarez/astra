import Foundation

/// The words both modes of `astra-workspace` answer with. The run's monitor
/// reads `job_id` and `status` from them, so they do not depend on the route.
enum WorkspaceToolText {
    static func describe(_ result: WorkspaceCommandResult) -> String {
        var lines = [
            "command: \(result.command)",
            "exit_code: \(result.exitCode)"
        ]
        if result.timedOut {
            lines.append("timed_out: true")
        }
        lines += [
            "stdout:",
            result.stdout.isEmpty ? "<empty>" : result.stdout,
            "stderr:",
            result.stderr.isEmpty ? "<empty>" : result.stderr
        ]
        return lines.joined(separator: "\n")
    }

    static func describe(_ job: WorkspaceManagedJobRecord) -> String {
        var lines = [
            "job_id: \(job.jobID)",
            "status: \(job.status.rawValue)",
            "runtime: \(job.runtime)",
            "command: \(job.command)"
        ]
        if let label = job.label {
            lines.append("label: \(label)")
        }
        if let progressProbe = job.progressProbe {
            lines.append("progress_probe: \(progressProbe)")
        }
        if let exitCode = job.exitCode {
            lines.append("exit_code: \(exitCode)")
        }
        if let lastHeartbeatAt = job.lastHeartbeatAt {
            lines.append("last_heartbeat_at: \(iso8601(lastHeartbeatAt))")
        }
        if let lastOutputAt = job.lastOutputAt {
            lines.append("last_output_at: \(iso8601(lastOutputAt))")
        }
        if let completedAt = job.completedAt {
            lines.append("completed_at: \(iso8601(completedAt))")
        }
        if let message = job.message {
            lines.append("message: \(message)")
        }
        lines += [
            "stdout_log: \(job.stdoutLogPath.isEmpty ? "<unavailable>" : job.stdoutLogPath)",
            "stderr_log: \(job.stderrLogPath.isEmpty ? "<unavailable>" : job.stderrLogPath)",
            "heartbeat: \(job.heartbeatPath.isEmpty ? "<unavailable>" : job.heartbeatPath)",
            "result: \(job.resultPath.isEmpty ? "<unavailable>" : job.resultPath)"
        ]
        return lines.joined(separator: "\n")
    }

    static func describe(_ tail: WorkspaceManagedJobTail) -> String {
        [
            "job_id: \(tail.jobID)",
            "stream: \(tail.stream)",
            tail.text.isEmpty ? "<empty>" : tail.text
        ].joined(separator: "\n")
    }

    private static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
