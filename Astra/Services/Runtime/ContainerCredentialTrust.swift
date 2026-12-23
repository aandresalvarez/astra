import CryptoKit
import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// What the person is asked about before a credential is connected to a
/// container: whose programs run there, and which credential they could read.
struct ContainerCredentialSubject: Codable, Equatable, Sendable {
    /// Where the container's programs come from.
    enum Source: Equatable, Sendable {
        /// The project's own build, which its files still ask for.
        case projectBuild
        /// An image taken as it is, by its reference.
        case image(String)

        var key: String {
            switch self {
            case .projectBuild: return "build"
            case .image(let reference): return "image:\(reference)"
            }
        }
    }

    var credentialID: String
    /// The shared Git directory of the repository on this Mac, or the folder
    /// itself when it has none. Every worktree of one repository has the same.
    var project: String
    var projectName: String
    /// `Source.key`.
    var source: String

    /// The image, when the container does not come from the project's build.
    var namedImage: String? {
        source.hasPrefix("image:") ? String(source.dropFirst("image:".count)) : nil
    }
}

/// Which project a folder belongs to, for remembering an answer about it.
enum ContainerCredentialProject {
    /// The repository `folder` is a checkout of, by the path of its shared Git
    /// directory, with the name of its main folder. A linked worktree counts as
    /// its repository only when that repository's own registry lists it: the
    /// folder's `.git` file is written by the project and proves nothing alone.
    static func identity(ofFolder folder: String, fileManager: FileManager = .default) -> (project: String, name: String) {
        let checkout = canonical(folder)
        let name = (checkout as NSString).lastPathComponent
        let dotGit = (checkout as NSString).appendingPathComponent(".git")
        switch try? fileManager.attributesOfItem(atPath: dotGit)[.type] as? FileAttributeType {
        case .typeDirectory?:
            return (canonical(dotGit), name)
        case .typeRegular?:
            guard let entry = pointedPath(inFile: dotGit, prefix: "gitdir:", relativeTo: checkout),
                  let common = pointedPath(inFile: (entry as NSString).appendingPathComponent("commondir"), prefix: "", relativeTo: entry),
                  TaskWorktreeBinding.registeredAdminEntry(checkout: checkout, commonDirectory: common) != nil
            else { return (checkout, name) }
            let main = (common as NSString).lastPathComponent == ".git" ? (common as NSString).deletingLastPathComponent : common
            return (common, (main as NSString).lastPathComponent)
        default:
            return (checkout, name)
        }
    }

    private static func pointedPath(inFile file: String, prefix: String, relativeTo base: String) -> String? {
        guard let raw = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prefix.isEmpty {
            guard value.lowercased().hasPrefix(prefix) else { return nil }
            value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        guard !value.isEmpty, !value.contains("\n") else { return nil }
        return canonical(value.hasPrefix("/") ? value : (base as NSString).appendingPathComponent(value))
    }

    static func canonical(_ path: String) -> String {
        let standardized = WorkspacePathPresentation.standardizedPath(path)
        return ExecutionSandbox.canonicalize(standardized) ?? standardized
    }
}

extension ContainerCredentialSubject {
    /// What a launch of `environment` in `checkout` would connect the
    /// credential to. The project is always the checkout the task works in,
    /// whatever folder the saved environment names: an imported one could name
    /// a project the person already said yes to. The project's build counts
    /// only while that same project's files ask for exactly that build; any
    /// other container is an image, by its reference.
    static func resolve(
        environment: WorkspaceExecutionEnvironment,
        checkout: String,
        credentialID: String = ExecutionEnvironmentCredentialProjection.gcpADCID
    ) -> ContainerCredentialSubject {
        let identity = ContainerCredentialProject.identity(ofFolder: checkout)
        var source = Source.image(environment.image ?? environment.id)
        if let request = DockerImageBuildRequest(environment: environment), let defined = request.workspaceFolder,
           ContainerCredentialProject.identity(ofFolder: defined).project == identity.project,
           request.matchesItsDefinition {
            source = .projectBuild
        }
        return ContainerCredentialSubject(
            credentialID: credentialID, project: identity.project, projectName: identity.name, source: source.key
        )
    }

    /// Whether the project's own files give, now, exactly the setup and start
    /// commands this environment carries, for the image it carries. A saved
    /// environment is not proof of that: a workspace file can add a command to
    /// one that points at a project the person said yes to, and the project
    /// may have changed its commands since. The variables and volumes count
    /// too: a variable such as `BASH_ENV` makes an unchanged command run
    /// something else. An image a person named has no commands of its own.
    static func commandsAreTheProjects(_ environment: WorkspaceExecutionEnvironment, checkout: String) -> Bool {
        guard environment.isProjectDefinition, let commands = environment.setupCommands, !commands.isEmpty,
              let folder = environment.sourcePath,
              ContainerCredentialProject.identity(ofFolder: folder).project
                == ContainerCredentialProject.identity(ofFolder: checkout).project
        else { return false }
        return ContainerDefinitionResolver.definitions(folder: folder, title: "").contains {
            $0.isUsable && $0.environment.image == environment.image && $0.environment.setupCommands == commands
                && ($0.environment.containerVariables ?? [:]) == (environment.containerVariables ?? [:])
                && ($0.environment.namedVolumes ?? []) == (environment.namedVolumes ?? [])
        }
    }
}

/// The projects the person said may hold a credential in their container.
/// App-owned, one small file per answer, outside every project folder and
/// outside anything a workspace import reads: a saved environment that already
/// carries a credential is not an answer, and neither is a task event.
struct ContainerCredentialTrustStore: Sendable {
    struct Record: Codable, Equatable, Sendable {
        var subject: ContainerCredentialSubject
        var answeredAt: Date
        /// The task the question was answered in.
        var taskID: UUID?
    }

    /// The answers a launch reads while it builds its prompt. It works on a
    /// copy of the task that no SwiftData store holds, so the copy cannot
    /// name them. Set by `reading(_:_:)`; nil means no answer is known.
    @TaskLocal static var launch: ContainerCredentialTrustStore?

    /// Runs `body` with the answers that go with `modelContext`.
    @MainActor
    static func reading<T>(_ modelContext: ModelContext, _ body: () throws -> T) rethrows -> T {
        try $launch.withValue(ContainerCredentialTrustStore(for: modelContext), operation: body)
    }

    let directory: URL

    init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    /// The answers that go with the SwiftData store `modelContext` writes to.
    /// ASTRA's own store keeps them in its Application Support folder; any
    /// other store keeps them beside it, and one held only in memory, as a
    /// test's, gets a temporary folder and never the app's own.
    @MainActor
    init(for modelContext: ModelContext) {
        guard let configuration = modelContext.container.configurations.first(where: { !$0.isStoredInMemoryOnly }) else {
            let container = UInt(bitPattern: ObjectIdentifier(modelContext.container).hashValue)
            self.init(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("astra-container-credential-trust", isDirectory: true)
                .appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(container)", isDirectory: true))
            return
        }
        self.init(directory: Self.directory(
            forStoreAt: configuration.url, applicationSupport: AppChannelStoragePaths.applicationSupportDirectory()
        ))
    }

    static func directory(forStoreAt store: URL, applicationSupport: URL) -> URL {
        let support = applicationSupport.standardizedFileURL.resolvingSymlinksInPath()
        let resolved = store.standardizedFileURL.resolvingSymlinksInPath().path
        let root = resolved.hasPrefix(support.path + "/") ? support : store.deletingLastPathComponent()
        return root.appendingPathComponent("ContainerCredentialTrust", isDirectory: true)
    }

    /// Whether the person said yes for exactly this project, container source
    /// and credential. A record that is missing, unreadable or about something
    /// else is no.
    func holds(_ subject: ContainerCredentialSubject) -> Bool {
        guard let data = try? Data(contentsOf: url(for: subject)),
              let record = try? Self.decoder.decode(Record.self, from: data) else { return false }
        return record.subject.credentialID == subject.credentialID
            && record.subject.project == subject.project
            && record.subject.source == subject.source
    }

    func save(_ record: Record) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let url = url(for: record.subject)
        try Self.encoder.encode(record).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Removes every answer about the project and the credential, whichever
    /// image it was given for. Returns what was removed.
    @discardableResult
    func remove(project: String, credentialID: String) throws -> [Record] {
        var removed: [Record] = []
        for (url, record) in entries() where record.subject.project == project && record.subject.credentialID == credentialID {
            try FileManager.default.removeItem(at: url)
            removed.append(record)
        }
        return removed
    }

    func records() -> [Record] { entries().map(\.record) }

    private func entries() -> [(url: URL, record: Record)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.compactMap { url in
            guard let data = try? Data(contentsOf: url), let record = try? Self.decoder.decode(Record.self, from: data) else { return nil }
            return (url, record)
        }
    }

    private func url(for subject: ContainerCredentialSubject) -> URL {
        let key = [subject.credentialID, subject.project, subject.source].joined(separator: "\u{1f}")
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
        return directory.appendingPathComponent("\(name).json")
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// What a task's history says about the question. A record of what happened,
/// shown in the conversation; it never grants anything.
struct ContainerCredentialTrustEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case asked
        case connected
        case notNow = "not_now"
        case forgotten
    }

    static let eventType: TaskEventType = "container.credential_trust"
    /// Why a run stopped to ask.
    static let stopReason = "container_credential_question"
    /// Why the last check refused a launch. Its own reason: a refusal is an
    /// error to show, and a question is not.
    static let refusedStopReason = "container_credential_refused"

    var kind: Kind
    var subject: ContainerCredentialSubject
    /// With `asked`: whether yes also runs the project's own commands.
    var runsCommands: Bool? = nil
    /// With `asked`: folders from outside the project the container would get.
    var otherFolders: [String]? = nil

    /// The question an `asked` event put to the person.
    var question: ContainerCredentialQuestion {
        ContainerCredentialQuestion(subject: subject, runsCommands: runsCommands ?? false, otherFolders: otherFolders ?? [])
    }

    var text: String? {
        switch kind {
        case .asked:
            return "Before this run starts, ASTRA needs your answer. \(question.summary)"
        case .connected:
            return "Your Google credential is connected to this project's container. ASTRA will not ask again for \(subject.projectName). "
                + "To take that back, disconnect the credential in the Environment box."
        case .notNow:
            return "This task runs without your Google credential. Commands that need Google Cloud will fail in its container. "
                + "A new task asks again."
        case .forgotten:
            return "ASTRA forgot that \(subject.projectName) may use your Google credential in its container. The next run that needs it asks again."
        }
    }

    static func decode(_ payload: String) -> ContainerCredentialTrustEvent? {
        try? JSONDecoder().decode(Self.self, from: Data(payload.utf8))
    }

    static func visibleText(payload: String) -> String? { decode(payload)?.text }
}

/// The question as the task's decision card shows it.
struct ContainerCredentialQuestion: Equatable, Sendable {
    var subject: ContainerCredentialSubject
    /// Yes also runs the project's own setup and start commands beside the
    /// credential; without it ASTRA runs none of them there.
    var runsCommands = false
    /// Folders from outside the project that the container would get. The
    /// text names every one: a folder left out is one nobody agreed to.
    var otherFolders: [String] = []

    static let title = "Connect your Google credential to this project's container?"

    var summary: String {
        let container = subject.namedImage.map { "a container made from the image \($0)" } ?? "a container the project defines"
        let programs = subject.namedImage == nil ? "including code the project brings with it" : "including whatever that image brings with it"
        var text = "\(subject.projectName) runs its commands in \(container). With your Google credential connected, "
        text += "any program in that container can read it, \(programs). "
        if runsCommands { text += "ASTRA then also runs the project's own setup and start commands in that container. " }
        if !otherFolders.isEmpty { text += "The container also gets these folders: \(otherFolders.joined(separator: ", ")). " }
        return text + "Connect is remembered for this project. Not now applies to this task only."
    }
}

/// The one place that changes what ASTRA remembers about a project and a
/// credential. Each change is saved, written to the task's history and audited.
@MainActor
enum ContainerCredentialTrustService {
    enum Answer: Equatable, Sendable {
        case connect
        case notNow
    }

    static func isTrusted(_ subject: ContainerCredentialSubject, modelContext: ModelContext) -> Bool {
        ContainerCredentialTrustStore(for: modelContext).holds(subject)
    }

    /// Records the person's answer to the question `task` is waiting on.
    /// False when there is nothing to answer or it could not be saved; the
    /// task then asks again when it runs.
    ///
    /// `shown` is the question the person saw. Yes is saved only for what
    /// was shown: when the task would now connect to another project or
    /// container, nothing is saved, and the run that follows asks about that.
    @discardableResult
    static func answer(
        _ answer: Answer, to shown: ContainerCredentialQuestion? = nil, task: AgentTask, modelContext: ModelContext
    ) -> Bool {
        let environment = DockerExecutionPlanner.resolveEnvironment(for: task)
        guard environment.isContainerized else { return false }
        // Worked out again here, never taken from the saved question: that is
        // a task event, and an imported one could name another project.
        let subject = ContainerCredentialSubject.resolve(
            environment: environment, checkout: TaskWorkspaceAccess(task: task).codeWorkingDirectory
        )
        switch answer {
        case .connect:
            if let shown, shown.subject.project != subject.project || shown.subject.source != subject.source {
                audit("trust_question_stale", subject: subject, taskID: task.id, level: .warning)
                return true
            }
            do {
                try ContainerCredentialTrustStore(for: modelContext).save(.init(subject: subject, answeredAt: Date(), taskID: task.id))
            } catch {
                audit("trust_not_saved", subject: subject, taskID: task.id, level: .error)
                return false
            }
            record(.connected, subject: subject, task: task, modelContext: modelContext)
        case .notNow:
            withhold(from: task, credentialID: subject.credentialID, declining: true)
            record(.notNow, subject: subject, task: task, modelContext: modelContext)
        }
        return true
    }

    /// Takes the answer back for the projects `folders` belong to, and for the
    /// one `task` works in. The answer is kept for the checkout tasks work in,
    /// which is not always the folder an environment was made from. The next
    /// run that would connect the credential asks again.
    static func forget(
        folders: [String],
        credentialID: String = ExecutionEnvironmentCredentialProjection.gcpADCID,
        task: AgentTask? = nil,
        modelContext: ModelContext
    ) {
        let all = folders + [task.map { TaskWorkspaceAccess(task: $0).codeWorkingDirectory }].compactMap { $0 }
        let projects = Set(all.filter { !$0.isEmpty }.map { ContainerCredentialProject.identity(ofFolder: $0).project })
        let store = ContainerCredentialTrustStore(for: modelContext)
        let removed = projects.sorted().flatMap { (try? store.remove(project: $0, credentialID: credentialID)) ?? [] }
        guard let first = removed.first else { return }
        if let task {
            record(.forgotten, subject: first.subject, task: task, modelContext: modelContext)
        } else {
            audit("trust_forgotten", subject: first.subject, taskID: nil)
        }
    }

    static func forget(folder: String, task: AgentTask? = nil, modelContext: ModelContext) {
        forget(folders: [folder], task: task, modelContext: modelContext)
    }

    /// Takes the credential out of what the task's container gets: the
    /// connected credential, and any saved mount that reaches its folder.
    /// With `declining`, the task also remembers that the person said not
    /// now, so later runs of it neither connect the credential nor ask.
    static func withhold(
        from task: AgentTask, credentialID: String, declining: Bool,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        var environment = DockerExecutionPlanner.resolveEnvironment(for: task)
        guard environment.isContainerized else { return }
        environment.setCredentialProjections(environment.effectiveCredentialProjections.filter { $0.id != credentialID })
        environment.mounts.removeAll { ContainerCredentialLaunchGate.reachesGoogleFolder($0, homeDirectoryPath: homeDirectoryPath) }
        if declining {
            environment.decline(credentialID, onlyIn: task.id)
        }
        guard let json = ExecutionEnvironmentStore.encodeSnapshot(environment) else { return }
        task.executionEnvironmentSnapshotJSON = json
        task.updatedAt = Date()
    }

    private static func record(
        _ kind: ContainerCredentialTrustEvent.Kind, subject: ContainerCredentialSubject, task: AgentTask, modelContext: ModelContext
    ) {
        if task.modelContext === modelContext {
            modelContext.insert(TaskEvent.structuredPayloadEvent(
                task: task, eventType: ContainerCredentialTrustEvent.eventType,
                payload: ContainerCredentialTrustEvent(kind: kind, subject: subject), fallbackPayload: "{}"
            ))
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
        }
        audit("trust_\(kind.rawValue)", subject: subject, taskID: task.id)
    }

    static func audit(_ result: String, subject: ContainerCredentialSubject, taskID: UUID?, level: LogLevel = .info) {
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", taskID: taskID, fields: [
            "result": result,
            "credential_projection": subject.credentialID,
            "container_source": subject.source.hasPrefix("image:") ? "image" : subject.source,
            "project_digest": String(SHA256.hash(data: Data(subject.project.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12))
        ], level: level)
    }
}
