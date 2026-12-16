import Foundation
import ASTRACore

/// Immutable launch facts cross the actor boundary; no task/model is retained
/// while potentially slow filesystem calls run off the main actor.
struct RuntimeHomeAccessRequest: Sendable {
    let runtime: AgentRuntimeID
    let policy: RuntimeHomeAccessPolicy
    var environment: [String: String]
    var workingDirectory: String
    var userHome: String
    var resumeSessionID: String? = nil
    var sandboxReceipt: ExecutionSandboxBoundaryReceipt? = nil
    var insideContainer = false
    var copilotHomeOverride: String? = nil
    var providersFileBlocks = true
    var currentUserID: uid_t = getuid()
}

enum RuntimeHomeAccessService {
    static let launchStopReason = "runtime_readiness_failed"

    static func checkID(for runtime: AgentRuntimeID) -> String {
        runtime == .copilotCLI ? CopilotHomeAccessCheck.readinessCheckID : "provider-home-access-\(runtime.rawValue)"
    }

    static func check(
        _ request: RuntimeHomeAccessRequest,
        inspector: @escaping @Sendable (RuntimeHomeAccessRequest) -> RuntimeReadinessCheck? = { RuntimeHomeAccessService.inspect($0) }
    ) async -> RuntimeReadinessCheck? {
        let work = Task.detached(priority: .utility) { inspector(request) }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// Synchronous core for deterministic filesystem tests. Production callers
    /// always use `check`, including readiness and post-failure diagnostics.
    static func inspect(_ request: RuntimeHomeAccessRequest) -> RuntimeReadinessCheck? {
        // Container launches run the same provider policy in the container,
        // with its real uid, home and mounts, immediately before exec.
        guard !request.insideContainer, !Task.isCancelled else { return nil }
        var copilotCheck: RuntimeReadinessCheck?
        var copilotHome: String?
        if request.runtime == .copilotCLI {
            let home = request.copilotHomeOverride ?? request.policy.roots.first?.path(
                environment: request.environment, userHome: request.userHome, workingDirectory: request.workingDirectory
            ) ?? (request.userHome as NSString).appendingPathComponent(".copilot")
            copilotHome = home
            copilotCheck = CopilotHomeAccessCheck.readinessCheck(for: CopilotHomeAccessCheck.inspect(
                home: home, resumeSessionID: request.resumeSessionID, environment: request.environment,
                workingDirectory: request.workingDirectory, sandboxReceipt: request.sandboxReceipt
            ), providersFileBlocks: request.providersFileBlocks)
            if copilotCheck?.state == .blocked { return copilotCheck }
        }
        var problems: [String] = []
        for root in request.policy.roots where root.isEnabled(environment: request.environment) {
            if Task.isCancelled { return nil }
            let path = copilotHome ?? root.path(environment: request.environment, userHome: request.userHome, workingDirectory: request.workingDirectory)
            if let issue = problem(path, directory: true, writable: root.writable, create: root.createIfMissing ?? root.writable, receipt: request.sandboxReceipt) {
                problems.append(issue)
                continue
            }
            // Copilot's richer check already applies config overrides/fallbacks.
            for file in root.files where request.runtime != .copilotCLI {
                if let issue = problem((path as NSString).appendingPathComponent(file), directory: false, writable: false, receipt: request.sandboxReceipt) {
                    problems.append(issue)
                }
            }
            for directory in root.directories {
                if let issue = problem((path as NSString).appendingPathComponent(directory), directory: true, writable: root.writable, create: root.writable, receipt: request.sandboxReceipt) {
                    problems.append(issue)
                }
            }
            for file in root.stateFiles {
                for statePath in file.paths(environment: request.environment, directory: path) {
                    if let issue = problem(statePath,
                                           directory: false, writable: true, create: true,
                                           privateOwner: file.requiresPrivateOwner ? request.currentUserID : nil, receipt: request.sandboxReceipt) {
                        problems.append(issue)
                    } else if let issue = problem((statePath as NSString).deletingLastPathComponent,
                                                  directory: true, writable: true, create: true, readable: false, receipt: request.sandboxReceipt) {
                        // SQLite must be able to create/update journals beside its database.
                        problems.append(issue)
                    }
                }
            }
            if let session = request.resumeSessionID, ProviderNativeSessionStore.isPlainSessionToken(session), let state = root.resumedState {
                let statePath = state.path(root: path, sessionID: session)
                // A new session can create state; a selected native session
                // must survive until this final launch check.
                if let issue = problem(statePath, directory: state.isDirectory, writable: true, required: true, receipt: request.sandboxReceipt) {
                    problems.append(issue)
                } else if !state.isDirectory,
                          let issue = problem((statePath as NSString).deletingLastPathComponent, directory: true, writable: true,
                                              create: true, readable: false, receipt: request.sandboxReceipt) {
                    problems.append(issue)
                }
            }
        }
        var extraFiles = request.policy.homeFilePaths(
            environment: request.environment, userHome: request.userHome, workingDirectory: request.workingDirectory
        )
        for variable in request.policy.environmentFiles {
            guard let path = request.environment[variable], !path.isEmpty else { continue }
            let absolute = path.hasPrefix("/") ? path : (request.workingDirectory as NSString).appendingPathComponent(path)
            if !FileManager.default.fileExists(atPath: absolute) { problems.append("\(variable) names an inaccessible file: \(absolute)") }
            else { extraFiles.append(absolute) }
        }
        for file in extraFiles {
            if let issue = problem(file, directory: false, writable: false, receipt: request.sandboxReceipt) {
                problems.append(issue)
            }
        }
        // These stores cannot be represented by one required path: Cursor uses
        // workspace hashes and OpenCode stores sessions as SQLite rows. Recheck
        // the exact launch environment here, off the UI actor, just as the path
        // checks above revalidate Copilot and Antigravity's selected state.
        if let session = request.resumeSessionID, [.cursorCLI, .openCodeCLI].contains(request.runtime) {
            guard !Task.isCancelled else { return nil }
            switch ProviderNativeSessionStore.lookup(runtime: request.runtime, sessionID: session,
                                                    userHome: request.userHome, environment: request.environment) {
            case .present: break
            case .absent: problems.append("the selected native session is missing; it cannot be resumed")
            case .unverifiable: problems.append("the selected native session could not be verified; restore access and retry")
            }
        }
        guard !problems.isEmpty else { return copilotCheck }
        return RuntimeReadinessCheck(
            id: checkID(for: request.runtime), title: "\(request.runtime.displayName) settings and state",
            detail: "\(request.runtime.displayName) cannot use its settings or state: \(problems.prefix(5).joined(separator: "; ")).",
            state: .blocked,
            remediation: "Restore access to these paths for your user, or correct the provider's configured home. If the task sandbox denies a path, review its folder access and read-only inputs. Then retry."
        )
    }

    private static func problem(
        _ path: String, directory: Bool, writable: Bool, create: Bool = false, required: Bool = false,
        readable: Bool = true, privateOwner: uid_t? = nil,
        receipt: ExecutionSandboxBoundaryReceipt?
    ) -> String? {
        let display = (path as NSString).abbreviatingWithTildeInPath
        var info = stat()
        if stat(path, &info) != 0 {
            let error = errno
            var link = stat()
            if lstat(path, &link) == 0 { return "\(display) is a broken link" }
            guard error == ENOENT else { return "\(display) is inaccessible" }
            if required { return "\(display) is missing; the selected session cannot be resumed" }
            guard create else { return nil }
            // The nearest folder above `path` that exists. A path that is not
            // absolute lists none: the parent of a relative path ends at the
            // empty string, whose parent is the empty string again, so the
            // open-ended walk this replaces never returned for one.
            var existingParent: String?
            for parent in FilePathForm.ancestors(of: path).dropFirst() {
                if stat(parent, &info) == 0 {
                    existingParent = parent
                    break
                }
                let parentError = errno
                var entry = stat()
                if lstat(parent, &entry) == 0 {
                    return "\(display) has a broken or inaccessible ancestor: \(parent)"
                }
                guard parentError == ENOENT, parent != "/" else { return "\(display) has an inaccessible parent" }
            }
            guard let parent = existingParent else { return "\(display) has an inaccessible parent" }
            guard (info.st_mode & S_IFMT) == S_IFDIR, access(parent, W_OK | X_OK) == 0,
                  !CopilotHomeAccessCheck.lockState(of: parent, followLinks: true).immutable else {
                return "\(display) cannot be created"
            }
        } else {
            let correctKind = directory ? (info.st_mode & S_IFMT) == S_IFDIR : (info.st_mode & S_IFMT) == S_IFREG
            guard correctKind else { return "\(display) has the wrong file type" }
            if let user = privateOwner, user != 0, info.st_uid != user {
                return "\(display) is owned by another user; private database permissions require ownership review"
            }
            let requiredAccess = (readable ? R_OK : 0) | (directory ? X_OK : 0)
            guard access(path, requiredAccess) == 0 else { return "\(display) is unreadable" }
            if writable, access(path, W_OK) != 0 || CopilotHomeAccessCheck.lockState(of: path, followLinks: true).any {
                return "\(display) is not writable"
            }
        }
        if let receipt {
            if receipt.explains(.init(operation: .read, path: path, detail: ""))
                || (writable && receipt.explains(.init(operation: .write, path: path, detail: ""))) {
                return "\(display) is denied by this task's sandbox"
            }
        }
        return nil
    }
}
