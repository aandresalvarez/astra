import Foundation
import ASTRACore
import ASTRAModels

enum CapabilityRuntimeResourceMatcher {
    private static var approvalRecordsLoaderForTesting: (() -> [CapabilityApprovalRecord])?
    private static let approvalRecordsLoaderLock = NSRecursiveLock()

    static func withApprovalRecordsLoaderForTesting<Result>(
        _ loader: @escaping () -> [CapabilityApprovalRecord],
        perform: () throws -> Result
    ) rethrows -> Result {
        approvalRecordsLoaderLock.lock()
        let previousLoader = approvalRecordsLoaderForTesting
        approvalRecordsLoaderForTesting = loader
        defer {
            approvalRecordsLoaderForTesting = previousLoader
            approvalRecordsLoaderLock.unlock()
        }
        return try perform()
    }

    static func packageDefinitions(library: CapabilityLibrary = CapabilityLibrary()) -> [PluginPackage] {
        if let pinned = CapabilityResolutionInputs.pinnedPackageDefinitions(for: library) {
            return pinned
        }
        return uniquePackages(cachedInstalledPackages(library: library) + PluginCatalog.builtInPackages)
    }

    static func packageDefinitionsFingerprint(library: CapabilityLibrary = CapabilityLibrary()) -> String {
        let directory = library.directory.standardizedFileURL
        let fingerprint = directoryFingerprint(for: directory)
        let builtInFingerprint = PluginCatalog.builtInPackages
            .map { "\($0.id):\($0.version)" }
            .sorted()
            .joined(separator: ",")
        return [
            directory.path,
            String(fingerprint.fileCount),
            String(fingerprint.latestModificationTime),
            builtInFingerprint
        ].joined(separator: "|")
    }

    /// The definitions a run in `workspace` resolves its plugins against: a
    /// launch copy's frozen ones (`Workspace.launchPluginDefinitions`, set
    /// when its request was submitted), else the library's. Every runtime
    /// consumer that projects plugin resources for a launch (skills, tools,
    /// MCP servers, browser adapters, prerequisites) reads this, so a plugin
    /// updated while a request waits changes none of them.
    static func packageDefinitions(
        for workspace: Workspace?,
        library: CapabilityLibrary = CapabilityLibrary()
    ) -> [PluginPackage] {
        if let frozen = workspace?.launchPluginDefinitions {
            return uniquePackages(frozen + PluginCatalog.builtInPackages)
        }
        return packageDefinitions(library: library)
    }

    /// A launch copy resolves against its frozen definitions
    /// (`packageDefinitions(for:)`), under the same policy gates.
    static func enabledPackages(
        for workspace: Workspace?,
        library: CapabilityLibrary = CapabilityLibrary(),
        approvalRecords: [CapabilityApprovalRecord]? = nil,
        packPolicy: PackResolvedPolicy? = nil
    ) -> [PluginPackage] {
        guard let workspace else { return [] }
        let definitions = enabledDefinitions(for: workspace, library: library)
        guard !definitions.isEmpty else { return [] }
        return packPolicyAllowedPackages(
            definitions,
            workspace: workspace,
            approvalRecords: approvalRecords,
            packPolicy: packPolicy,
            resolvePackPolicyIfNeeded: true
        )
    }

    /// Resolves enabled packages from an already-loaded definition list, without
    /// touching the filesystem. SwiftUI `body`-path callers pass
    /// the catalog they have already cached in view state so capability
    /// resolution stays off the synchronous I/O path — the `library`-backed
    /// overload above re-derives the fingerprint on every call, which is fine for
    /// runtime/launch callers but is a per-frame scan when invoked from `body`.
    /// Built-ins are merged in so the result matches `packageDefinitions()`.
    static func enabledPackages(
        for workspace: Workspace?,
        in definitions: [PluginPackage],
        approvalRecords: [CapabilityApprovalRecord]? = nil,
        packPolicy: PackResolvedPolicy? = nil
    ) -> [PluginPackage] {
        guard let workspace else { return [] }
        let enabledIDs = Set(workspace.enabledCapabilityIDs)
        guard !enabledIDs.isEmpty else { return [] }
        return packPolicyAllowedPackages(
            uniquePackages(definitions + PluginCatalog.builtInPackages)
                .filter { enabledIDs.contains($0.id) },
            workspace: workspace,
            approvalRecords: approvalRecords,
            packPolicy: packPolicy,
            resolvePackPolicyIfNeeded: false
        )
    }

    /// The definitions of every plugin the workspace has on, before any policy.
    private static func enabledDefinitions(for workspace: Workspace, library: CapabilityLibrary = CapabilityLibrary()) -> [PluginPackage] {
        let enabledIDs = Set(workspace.enabledCapabilityIDs)
        guard !enabledIDs.isEmpty else { return [] }
        return packageDefinitions(for: workspace, library: library).filter { enabledIDs.contains($0.id) }
    }

    static func enabledPackageIDs(in workspace: Workspace?) -> Set<String> {
        Set(workspace.map { enabledDefinitions(for: $0) }?.map(\.id) ?? [])
    }

    /// `enabledPackages` a launch may hand to the agent: less those waiting
    /// for approval.
    static func launchablePackages(for workspace: Workspace?) -> [PluginPackage] {
        let withheld = Set(withheldPackages(for: workspace).map(\.id))
        return enabledPackages(for: workspace).filter { !withheld.contains($0.id) }
    }

    /// The plugins that are on but wait for approval, whatever else blocks them:
    /// the check before a launch may let a turn about something else go on. Read before the pack
    /// policy, which may already have dropped one from `enabledPackages`: its
    /// pinned skills and snapshots must stay out of the launch all the same.
    /// The records are always read, because an approved definition can still
    /// have a record its contents no longer match. Read as an admin, so that a
    /// draft limited to a role is withheld too.
    static func withheldPackages(for workspace: Workspace?) -> [PluginPackage] {
        guard let workspace else { return [] }
        let packages = enabledDefinitions(for: workspace)
        guard !packages.isEmpty else { return [] }
        let context = CapabilityCatalogPolicyContext.currentUser(
            workspace: workspace,
            approvalRecords: loadedApprovalRecords(),
            packPolicy: .empty
        )
        return packages.filter { CapabilityCatalogPolicy.decision(for: $0, context: context).awaitsApproval }
    }

    /// What tells a plugin's skill in a row that records no plugin. A name is
    /// not enough, since the row may be the user's own; the instructions have
    /// to be the same too.
    static func copyKey(name: String, instructions: String) -> String {
        normalizedName(name) + "\n" + instructions.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func copyKeys(of packages: [PluginPackage]) -> Set<String> {
        Set(packages.flatMap(\.skills).flatMap { skill in
            [skill.behaviorInstructions, PluginSkillDenials.folded(into: skill)].map { copyKey(name: skill.name, instructions: $0) }
        })
    }

    /// The same for a tool: the same name running the same command.
    static func copyKey(name: String, type: String, command: String, arguments: String) -> String {
        [normalizedName(name), normalizedName(type)].joined(separator: "\n") + "\n"
            + [command, arguments].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
    }

    static func toolCopyKeys(of packages: [PluginPackage]) -> Set<String> {
        Set(packages.flatMap(\.localTools).map {
            copyKey(name: $0.name, type: $0.toolType, command: $0.command, arguments: $0.arguments)
        })
    }

    /// Nil for a row that records its plugin.
    static func copyKey(of tool: LocalTool) -> String? {
        guard normalizedOrigin(tool.originPackageID).isEmpty else { return nil }
        return copyKey(name: tool.name, type: tool.toolType, command: tool.command, arguments: tool.arguments)
    }

    /// Nil for a row that records its plugin.
    static func copyKey(of skill: Skill) -> String? {
        guard normalizedOrigin(skill.originPackageID).isEmpty else { return nil }
        return copyKey(name: skill.name, instructions: skill.behaviorInstructions)
    }

    /// Those of `packages` every policy lets run. `enabledPackages` applies one
    /// only under a pack policy, so it can still hold a blocked plugin. Read as
    /// the check before a launch does (`AgentRuntimeLaunchPreflight`): as a
    /// workspace user, not an admin.
    static func runnablePackageIDs(_ packages: [PluginPackage], in workspace: Workspace?) -> Set<String> {
        guard let workspace else { return [] }
        let context = CapabilityCatalogPolicyContext.workspaceUser(workspace: workspace, approvalRecords: loadedApprovalRecords())
        return Set(packages.filter { CapabilityCatalogPolicy.decision(for: $0, context: context).canRun }.map(\.id))
    }

    static func isOrigin(_ originPackageID: String?, in packageIDs: Set<String>) -> Bool {
        packageIDs.contains(normalizedOrigin(originPackageID))
    }

    static func skillMatches(_ pluginSkill: PluginSkill, skill: Skill) -> Bool {
        normalizedName(pluginSkill.name) == normalizedName(skill.name)
    }

    static func packageSkillMatches(
        _ pluginSkill: PluginSkill,
        package: PluginPackage,
        skill: Skill
    ) -> Bool {
        let packageID = normalizedOrigin(skill.originPackageID)
        let componentID = normalizedOrigin(skill.originComponentID)
        if packageID == package.id, !componentID.isEmpty {
            return componentID == CapabilityResourceOrigin.componentID(for: pluginSkill)
        }
        return skillMatches(pluginSkill, skill: skill)
    }

    static func preferredPackageSkill(
        _ pluginSkill: PluginSkill,
        package: PluginPackage,
        candidates: [Skill]
    ) -> Skill? {
        candidates
            .filter { packageSkillMatches(pluginSkill, package: package, skill: $0) }
            .sorted { prefers($0, over: $1, pluginSkill: pluginSkill, package: package) }
            .first
    }

    static func connectorMatches(_ pluginConnector: PluginConnector, connector: Connector) -> Bool {
        if normalizedName(pluginConnector.name) == normalizedName(connector.name) {
            return true
        }

        let packageServiceType = normalizedServiceType(pluginConnector.serviceType)
        guard !packageServiceType.isEmpty, packageServiceType != "custom" else {
            return false
        }
        return packageServiceType == normalizedServiceType(connector.serviceType)
    }

    static func toolMatches(_ pluginTool: PluginLocalTool, tool: LocalTool) -> Bool {
        if normalizedName(pluginTool.name) == normalizedName(tool.name) {
            return true
        }
        return normalizedName(pluginTool.toolType) == normalizedName(tool.toolType)
            && normalizedName(pluginTool.command) == normalizedName(tool.command)
            && normalizedName(pluginTool.arguments) == normalizedName(tool.arguments)
    }

    static func normalizedServiceType(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func normalizedName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func prefers(
        _ lhs: Skill,
        over rhs: Skill,
        pluginSkill: PluginSkill,
        package: PluginPackage
    ) -> Bool {
        let componentID = CapabilityResourceOrigin.componentID(for: pluginSkill)
        let lhsOwnership = ownershipRank(lhs, packageID: package.id, componentID: componentID)
        let rhsOwnership = ownershipRank(rhs, packageID: package.id, componentID: componentID)
        if lhsOwnership != rhsOwnership {
            return lhsOwnership > rhsOwnership
        }

        let lhsIsCurrent = lhs.originPackageVersion == package.version
        let rhsIsCurrent = rhs.originPackageVersion == package.version
        if lhsIsCurrent != rhsIsCurrent {
            return lhsIsCurrent
        }

        if let lhsVersion = lhs.originPackageVersion.flatMap(SemanticVersion.init(string:)),
           let rhsVersion = rhs.originPackageVersion.flatMap(SemanticVersion.init(string:)),
           lhsVersion != rhsVersion {
            return lhsVersion > rhsVersion
        }
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func ownershipRank(
        _ skill: Skill,
        packageID: String,
        componentID: String
    ) -> Int {
        let originPackageID = normalizedOrigin(skill.originPackageID)
        let originComponentID = normalizedOrigin(skill.originComponentID)
        if originPackageID == packageID, originComponentID == componentID {
            return 3
        }
        if originPackageID == packageID {
            return 2
        }
        return 1
    }

    private static func normalizedOrigin(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private struct DirectoryFingerprint: Equatable {
        let fileCount: Int
        let latestModificationTime: TimeInterval
    }

    private struct PackageCacheEntry {
        let fingerprint: DirectoryFingerprint
        let packages: [PluginPackage]
    }

    private static let cacheLock = NSLock()
    private static var packageCache: [String: PackageCacheEntry] = [:]

    private static func cachedInstalledPackages(library: CapabilityLibrary) -> [PluginPackage] {
        let directory = library.directory.standardizedFileURL
        let key = directory.path
        let fingerprint = directoryFingerprint(for: directory)

        cacheLock.lock()
        if let cached = packageCache[key], cached.fingerprint == fingerprint {
            cacheLock.unlock()
            return cached.packages
        }
        cacheLock.unlock()

        let packages = library.installedPackages()

        cacheLock.lock()
        packageCache[key] = PackageCacheEntry(fingerprint: fingerprint, packages: packages)
        cacheLock.unlock()

        return packages
    }

    private static func packPolicyAllowedPackages(
        _ packages: [PluginPackage],
        workspace: Workspace,
        approvalRecords: [CapabilityApprovalRecord]?,
        packPolicy suppliedPackPolicy: PackResolvedPolicy?,
        resolvePackPolicyIfNeeded: Bool
    ) -> [PluginPackage] {
        // A plugin whose activation awaits Update doesn't run.
        let packages = PluginRuntimeProjection.runnable(packages, in: workspace)
        guard !packages.isEmpty else { return [] }
        let packPolicy = suppliedPackPolicy
            ?? (resolvePackPolicyIfNeeded ? PackWorkspacePolicyProvider.resolvedPolicy(for: workspace) : .empty)
        guard packPolicy.affectsCapabilityRuntimeExposure else { return packages }
        let context = CapabilityCatalogPolicyContext.currentUser(
            workspace: workspace,
            approvalRecords: resolvedApprovalRecords(
                approvalRecords,
                packages: packages,
                packPolicy: packPolicy
            ),
            packPolicy: packPolicy
        )
        return packages.filter {
            CapabilityCatalogPolicy.decision(for: $0, context: context).canRun
        }
    }

    private static func resolvedApprovalRecords(
        _ approvalRecords: [CapabilityApprovalRecord]?,
        packages: [PluginPackage],
        packPolicy: PackResolvedPolicy
    ) -> [CapabilityApprovalRecord] {
        if let approvalRecords {
            return approvalRecords
        }
        guard needsApprovalRecords(packages: packages, packPolicy: packPolicy) else {
            return []
        }
        return loadedApprovalRecords()
    }

    private static func loadedApprovalRecords() -> [CapabilityApprovalRecord] {
        approvalRecordsLoaderLock.lock()
        defer { approvalRecordsLoaderLock.unlock() }
        return approvalRecordsLoaderForTesting?() ?? CapabilityApprovalStore().records()
    }

    private static func needsApprovalRecords(packages: [PluginPackage], packPolicy: PackResolvedPolicy) -> Bool {
        if packPolicy.hasReviewGateRules {
            return true
        }
        return packages.contains { package in
            package.governance.approvalStatus != .approved
        }
    }

    private static func directoryFingerprint(for directory: URL) -> DirectoryFingerprint {
        guard let urls = try? HostFileAccessBroker().contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles],
            intent: .astraManagedStorage(root: directory)
        ) else {
            return DirectoryFingerprint(fileCount: 0, latestModificationTime: 0)
        }

        var latestModificationTime: TimeInterval = 0
        var fileCount = 0
        for url in urls {
            // Asset-backed packages (CapabilityLibrary.install(_:) for a
            // package whose icon is .asset) install as a directory holding
            // CapabilityPackageSourceReader.manifestFileName plus the icon
            // file, not a top-level JSON file — mirror installedPackages()'s
            // directory-vs-JSON-file split so those installs/updates/removals
            // change this fingerprint too, instead of only top-level packages.
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory == true {
                let manifestURL = url.appendingPathComponent(CapabilityPackageSourceReader.manifestFileName)
                guard let manifestDate = try? manifestURL.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate else {
                    continue
                }
                fileCount += 1
                latestModificationTime = max(latestModificationTime, manifestDate.timeIntervalSince1970)
                continue
            }
            guard url.pathExtension == "json" else { continue }
            fileCount += 1
            let modificationDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            latestModificationTime = max(latestModificationTime, modificationDate.timeIntervalSince1970)
        }

        return DirectoryFingerprint(
            fileCount: fileCount,
            latestModificationTime: latestModificationTime
        )
    }

    private static func uniquePackages(_ packages: [PluginPackage]) -> [PluginPackage] {
        var seen = Set<String>()
        return packages.filter { seen.insert($0.id).inserted }
    }
}
