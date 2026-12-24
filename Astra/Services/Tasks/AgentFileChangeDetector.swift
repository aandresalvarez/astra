import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

enum AgentFileChangeDetector {
    struct FileFingerprint: Equatable {
        let size: UInt64
        let modifiedAt: Date?
        let checksum: UInt64?
    }

    /// `git status --porcelain`, waited on by a dispatch worker: on a large
    /// checkout it takes seconds, which the main actor used to spend frozen
    /// right after a send.
    static func gitStatusSnapshot(workspacePath: String) async -> Set<String> {
        let safe = await HostGitSafety.prepared(checkout: workspacePath, arguments: ["status", "--porcelain"])
        return await BlockingWork.run {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git", "-C", workspacePath] + safe.arguments
            process.environment = safe.environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            let output: Data
            do {
                try process.run()
                // Drain while Git runs. Waiting first deadlocks when status
                // output fills the pipe on a checkout with many dirty files.
                output = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
            } catch {
                return []
            }
            guard process.terminationStatus == 0 else { return [] }
            let text = String(data: output, encoding: .utf8) ?? ""
            return Set(text.split(separator: "\n").map(String.init))
        }
    }

    static func publicationWorkspaceBaseline(
        runID: UUID,
        workspacePath: String,
        beforeGitStatus: Set<String>
    ) -> TaskGitPublicationWorkspaceBaseline? {
        let paths = absolutePaths(fromGitStatus: beforeGitStatus, workspacePath: workspacePath)
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            .sorted()
        guard !paths.isEmpty else { return nil }
        return TaskGitPublicationWorkspaceBaseline(runID: runID, dirtyPaths: paths)
    }

    /// Off the main actor: `git status`, fingerprints and the fallback scan
    /// all block on a child process or the filesystem, and the run's changed
    /// paths are the only thing the main actor needs from them.
    @MainActor
    static func appendInferredFileChanges(
        to run: TaskRun,
        task: AgentTask,
        modelContext: ModelContext,
        workspacePath: String,
        beforeGitStatus: Set<String>,
        beforeDirtyFingerprints: [String: FileFingerprint],
        runStart: Date
    ) async {
        let afterGitStatus = await gitStatusSnapshot(workspacePath: workspacePath)
        let paths = await BlockingWork.run {
            inferredChangedPaths(
                workspacePath: workspacePath,
                beforeGitStatus: beforeGitStatus,
                afterGitStatus: afterGitStatus,
                beforeDirtyFingerprints: beforeDirtyFingerprints,
                runStart: runStart
            )
        }
        recordInferredFileChanges(paths, to: run, task: task, modelContext: modelContext, workspacePath: workspacePath)
    }

    static func inferredChangedPaths(
        workspacePath: String,
        beforeGitStatus: Set<String>,
        afterGitStatus: Set<String>,
        beforeDirtyFingerprints: [String: FileFingerprint],
        runStart: Date
    ) -> Set<String> {
        var paths = Set<String>()
        let hostFileAccess = HostFileAccessBroker()
        if !afterGitStatus.isEmpty || !beforeGitStatus.isEmpty {
            for line in afterGitStatus.subtracting(beforeGitStatus) {
                if let path = absolutePath(fromGitStatusLine: line, workspacePath: workspacePath) {
                    paths.insert(path)
                }
            }

            let dirtyCandidates = absolutePaths(
                fromGitStatus: afterGitStatus.union(beforeGitStatus),
                workspacePath: workspacePath
            )
            let afterDirtyFingerprints = fileFingerprints(
                for: dirtyCandidates,
                workspacePath: workspacePath,
                hostFileAccess: hostFileAccess
            )
            for path in dirtyCandidates {
                guard let before = beforeDirtyFingerprints[path],
                      afterDirtyFingerprints[path] != before else { continue }
                paths.insert(path)
            }
            paths.formUnion(recentlyModifiedFiles(
                workspacePath: workspacePath,
                since: runStart,
                limitedTo: dirtyCandidates,
                hostFileAccess: hostFileAccess
            ))
        } else {
            paths.formUnion(recentlyModifiedFiles(
                workspacePath: workspacePath,
                since: runStart,
                hostFileAccess: hostFileAccess
            ))
        }
        return paths
    }

    @MainActor
    private static func recordInferredFileChanges(
        _ paths: Set<String>,
        to run: TaskRun,
        task: AgentTask,
        modelContext: ModelContext,
        workspacePath: String
    ) {
        let userPaths = paths.filter { !isIgnoredRuntimePath($0, workspacePath: workspacePath) }
        let existing = Set(run.fileChanges.map(\.path))
        // Publication ownership is derived from these durable run changes.
        // Capping a Git-backed change set makes later code unable to
        // distinguish task work from pre-existing user edits, so retain every
        // detected path. The fallback filesystem scan remains independently
        // bounded above when Git status is unavailable.
        for path in userPaths.subtracting(existing).sorted() {
            let change = FileChange(
                path: path,
                changeType: .edit,
                content: "Detected after Copilot run",
                oldString: nil,
                newString: nil,
                timestamp: Date()
            )
            let storedChange = StoredFileChange(from: change)
            run.appendFileChange(storedChange)
            TaskArtifactPersistenceService.persistFileChangeArtifact(storedChange, for: task, modelContext: modelContext)
        }
    }

    static func absolutePaths(fromGitStatus lines: Set<String>, workspacePath: String) -> Set<String> {
        Set(lines.compactMap { absolutePath(fromGitStatusLine: $0, workspacePath: workspacePath) })
    }

    static func fileFingerprints(
        for paths: Set<String>,
        workspacePath: String? = nil,
        hostFileAccess: HostFileAccessBroker = HostFileAccessBroker()
    ) -> [String: FileFingerprint] {
        let intent = workspacePath.map {
            HostFileAccessIntent.implicitScan(root: URL(fileURLWithPath: $0, isDirectory: true))
        } ?? .explicitUserSelection
        return Dictionary(uniqueKeysWithValues: paths.compactMap { path in
            guard let fingerprint = fileFingerprint(
                path: path,
                hostFileAccess: hostFileAccess,
                intent: intent
            ) else { return nil }
            return (path, fingerprint)
        })
    }

    private static func absolutePath(fromGitStatusLine line: String, workspacePath: String) -> String? {
        let pathPart = String(line.dropFirst(min(3, line.count))).trimmingCharacters(in: .whitespaces)
        let normalized = pathPart.components(separatedBy: " -> ").last ?? pathPart
        guard !normalized.isEmpty else { return nil }
        return (workspacePath as NSString).appendingPathComponent(normalized)
    }

    private static func fileFingerprint(
        path: String,
        hostFileAccess: HostFileAccessBroker,
        intent: HostFileAccessIntent
    ) -> FileFingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = attributes[.modificationDate] as? Date
        let checksum: UInt64?
        if size <= 5_000_000,
           let data = try? hostFileAccess.readData(at: URL(fileURLWithPath: path), intent: intent) {
            checksum = data.reduce(UInt64(14_695_981_039_346_656_037)) { partial, byte in
                (partial ^ UInt64(byte)) &* 1_099_511_628_211
            }
        } else {
            checksum = nil
        }
        return FileFingerprint(size: size, modifiedAt: modified, checksum: checksum)
    }

    private static func recentlyModifiedFiles(
        workspacePath: String,
        since: Date,
        limitedTo candidates: Set<String>? = nil,
        hostFileAccess: HostFileAccessBroker = HostFileAccessBroker()
    ) -> Set<String> {
        let root = URL(fileURLWithPath: workspacePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let normalizedCandidates = candidates.map { paths in
            Set(paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path })
        }
        let intent = HostFileAccessIntent.implicitScan(root: root)
        guard let enumerator = hostFileAccess.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            intent: intent
        ) else { return [] }

        var result = Set<String>()
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
            visited += 1
            if visited > 5000 { break }
            let itemURL = url
                .resolvingSymlinksInPath()
                .standardizedFileURL
            guard itemURL.path.hasPrefix(rootPath) else { continue }
            if hostFileAccess.shouldSkip(itemURL, intent: intent) {
                enumerator.skipDescendants()
                continue
            }
            let rel = String(itemURL.path.dropFirst(rootPath.count))
            if isIgnoredRuntimeRelativePath(rel) {
                continue
            }
            if let normalizedCandidates, !normalizedCandidates.contains(itemURL.path) {
                continue
            }
            guard let values = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified >= since else {
                continue
            }
            result.insert(itemURL.path)
            if result.count >= 50 { break }
        }
        return result
    }

    private static func isIgnoredRuntimePath(_ path: String, workspacePath: String) -> Bool {
        let workspaceURL = URL(fileURLWithPath: workspacePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let rootPath = workspaceURL.path.hasSuffix("/") ? workspaceURL.path : workspaceURL.path + "/"
        let normalized = URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        guard normalized.hasPrefix(rootPath) else { return false }
        let rel = String(normalized.dropFirst(rootPath.count))
        return isIgnoredRuntimeRelativePath(rel)
    }

    private static func isIgnoredRuntimeRelativePath(_ relativePath: String) -> Bool {
        let rel = relativePath.replacingOccurrences(of: "\\", with: "/")
        // `.git`, `node_modules`, and `.build` used to be spelled here as
        // root-anchored prefixes, which missed both a nested `node_modules` and
        // `.venv` entirely — a virtualenv built inside a task folder recorded
        // ~15,000 `StoredFileChange` rows that the UI then had to filter out on
        // every context refresh. The shared list matches per component, at any
        // depth.
        if TaskOutputArtifactPathPolicy.hasGeneratedDependencyComponent(rel) {
            return true
        }
        return rel.hasPrefix(".astra/")
            || rel.hasPrefix(".agentflow/")
            || rel.hasPrefix(".codex/")
            || rel.hasPrefix(".claude/")
            || rel.hasPrefix(".gemini/")
            || rel == "cache/projects.json"
    }
}
