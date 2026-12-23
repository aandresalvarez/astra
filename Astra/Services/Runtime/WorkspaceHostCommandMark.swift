import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence
import WorkspaceToolSupport

/// A provider that reaches the container through its own shell can also run a
/// project's tool on the Mac by mistake. ASTRA cannot stop that; it says so in
/// the conversation, once for each run.
struct WorkspaceHostCommandMark: Codable, Equatable, Sendable {
    static let eventType: TaskEventType = "container.host_command"

    /// The container's tools that ran on the Mac, in the order they ran.
    var tools: [String]

    var text: String {
        let shown = tools.prefix(4).map { "`\($0)`" }.joined(separator: ", ")
            + (tools.count > 4 ? " and \(tools.count - 4) more" : "")
        return "Ran on the Mac instead of in the project's container: \(shown). The container has its own version."
    }

    static func visibleText(payload: String) -> String? {
        guard let mark = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)), !mark.tools.isEmpty else { return nil }
        return mark.text
    }

    /// The tools of the container that these shell commands name.
    static func tools(ranBy commands: [String], containerTools: Set<String>) -> [String] {
        var found: [String] = []
        for command in commands {
            let text = ProviderToolSemantics.semanticShellCommand(command)
            for words in LocalShellCommands.simpleCommands(text) ?? [] {
                let program = words.first { $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\+?="#, options: .regularExpression) == nil }
                guard let name = program.map({ ($0 as NSString).lastPathComponent }), containerTools.contains(name),
                      !everydayPrograms.contains(name), !found.contains(name) else { continue }
                found.append(name)
            }
        }
        return found
    }

    /// Programs every system has and that answer the same on both sides, so
    /// that running one on the Mac is not a mistake. Git is the user's own.
    private static let everydayPrograms = Set("""
        [ awk base64 basename bash cat chgrp chmod chown cksum clear cmp comm cp curl cut date dd df diff dirname du echo
        egrep env expand expr false fgrep file find fold gawk git grep groups gunzip gzip head hostname id join jq kill
        less link ln ls md5sum mkdir mktemp more mv nl nohup od paste patch pgrep pkill printenv printf ps pwd readlink
        realpath rev rg rm rmdir scp sed seq sh sha1sum sha256sum sleep sort split ssh stat strings stty tac tail tar tee
        test timeout top touch tr true truncate tty uname uniq unlink unzip uptime wc wget which who whoami xargs xxd xz
        yes zcat zip zsh
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}

/// What each running relay run's container has on its `PATH`. Read once the
/// container is ready and before the provider starts, used and dropped when
/// the run ends, and lost with ASTRA: then nothing is marked.
@MainActor
enum WorkspaceContainerToolList {
    private static var toolsByRun: [UUID: Set<String>] = [:]

    static func note(_ tools: Set<String>, runID: UUID) { toolsByRun[runID] = tools }

    static func tools(for runID: UUID) -> Set<String>? { toolsByRun[runID] }

    /// Asks the container, off the main thread. One `docker exec` with its
    /// own short timeout; a container that does not answer marks nothing.
    static func load(for runID: UUID, configuration: WorkspaceToolConfiguration) async {
        let tools = await Task.detached(priority: .utility) {
            DockerWorkspaceCommandExecutor(configuration: configuration).containerTools()
        }.value
        note(tools, runID: runID)
    }

    /// Records the run's commands that belonged in its container. Returns
    /// whether it recorded something.
    @discardableResult
    static func recordHostCommands(task: AgentTask, run: TaskRun, modelContext: ModelContext) -> Bool {
        guard let containerTools = toolsByRun.removeValue(forKey: run.id), !containerTools.isEmpty else { return false }
        let events = TaskHistoryRead.events(for: task, runID: run.id)
        // A call refused permission did not run.
        let denied = Set(events.filter { $0.type == ToolOperationRecord.eventType }
            .flatMap { ToolOperationBatch.decode(from: $0.payload)?.operations ?? [] }
            .filter { $0.providerStatus == ToolOperationRecord.deniedStatus }
            .compactMap(\.useEventID))
        let commands = events
            .filter { $0.type == TaskEventTypes.Tool.use.rawValue && !denied.contains($0.id) }
            .sorted { $0.timestamp < $1.timestamp }
            .compactMap { AgentExternalActionObserver.shellCommandText(fromToolUsePayload: $0.payload) }
            .map(AgentExternalActionObserver.commandText(fromSummary:))
        let tools = WorkspaceHostCommandMark.tools(ranBy: commands, containerTools: containerTools)
        guard !tools.isEmpty else { return false }
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task, eventType: WorkspaceHostCommandMark.eventType, payload: WorkspaceHostCommandMark(tools: tools), run: run
        ))
        AppLogger.audit(.executionEnvironmentChanged, category: "Worker", taskID: task.id, fields: [
            "source": "workspace_host_command", "run_id": run.id.uuidString,
            "tool_count": String(tools.count), "tools": tools.prefix(8).joined(separator: ",")
        ])
        return true
    }
}
