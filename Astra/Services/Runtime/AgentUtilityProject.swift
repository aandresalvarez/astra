import Foundation
import ASTRACore
import ASTRAModels

/// What a helper call (a title, a commit text, a verifier) may take from the
/// project. Helper programs always run on the Mac, also when the task's own
/// provider is placed inside the container, so a project any container can
/// write must not choose what they start (`ContainerTaskProjectSettings`).
enum AgentUtilityProject: Codable, Equatable {
    /// No container writes the project: the provider reads it as it always did.
    case asUsual
    /// A container can write it, so the provider's own switches apply.
    case containerCanWrite
    /// The call starts in an empty folder and is not told of the project.
    case leftOut
    /// The call starts in an empty folder and may read the project's files.
    case addedFolder(String)

    /// Of the task the call is for, or of the workspace when there is none. A
    /// task without a saved environment takes the workspace's, as its next run
    /// does; a draft saves it when it is made, before any planning.
    static func of(_ task: AgentTask?, in workspace: Workspace? = nil) -> AgentUtilityProject {
        let saved = task?.executionEnvironmentSnapshotJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let environment = saved.isEmpty ? (task?.workspace ?? workspace)?.activeExecutionEnvironmentJSON : saved
        return ExecutionEnvironmentStore.decode(environment).isContainerized ? .containerCanWrite : .asUsual
    }

    var addedFolders: [String] {
        if case .addedFolder(let path) = self { return [path] }
        return []
    }
}

/// Whether a helper call needs the project's files or has all it needs in its
/// prompt. Every caller says so: one that needs nothing starts outside a
/// project a container can write, which holds for every provider.
enum AgentUtilityProjectUse {
    case unused
    case read
}

enum AgentUtilityLaunchFolder {
    /// Runs `body` in a new empty folder and removes it. A folder that cannot
    /// be made fails the call; it never starts in the project instead.
    static func withEmpty(
        _ body: (_ folder: String) async -> AgentUtilityRunResult
    ) async -> AgentUtilityRunResult {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-helper-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return .init(exitCode: -1, output: "", error: "The helper's empty working folder could not be created.")
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        return await body(folder.path)
    }
}
