import CryptoKit
import Foundation
import Observation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

struct TaskRuntimeAdmissionCandidate {
    let runtime: AgentRuntimeID
    let capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot
    let launchResourcePlan: TaskLaunchResourcePlan
    let requirements: TaskRuntimeRequirementSet
    let incompatibilities: [TaskRuntimeIncompatibility]
    let policyDiagnostics: [PolicyDiagnostic]
    let runtimeEvidence: [String]
    let contractDigest: String

    var isEligible: Bool {
        incompatibilities.isEmpty
            && !policyDiagnostics.contains { $0.severity == .blocked }
    }

    var blockingReason: String? {
        if let incompatibility = incompatibilities.first {
            // A provider with no way into the container says so plainly.
            if case .missingDockerWorkspaceShell = incompatibility,
               let phrasing = incompatibility.launchBlockPhrasing(runtime: runtime, suggestedRuntime: nil) {
                return phrasing.message
            }
            return incompatibility.userFacingName
        }
        return policyDiagnostics.first {
            $0.severity == PolicyDiagnosticSeverity.blocked
        }?.message
    }
}

struct TaskRuntimeEligibilitySnapshot {
    let taskID: UUID
    let intent: TaskTurnIntentSnapshot
    let requestedRuntime: AgentRuntimeID
    let selectedRuntime: AgentRuntimeID
    let candidates: [AgentRuntimeID: TaskRuntimeAdmissionCandidate]
    let launchBlock: TaskRuntimeCompatibilityLaunchBlock?

    var selectedCandidate: TaskRuntimeAdmissionCandidate {
        candidates[selectedRuntime] ?? candidates[requestedRuntime]!
    }

    var suggestedRuntime: AgentRuntimeID? {
        launchBlock?.suggestedRuntime
    }

    /// Carries forward verdicts for runtimes this evaluation did not score.
    ///
    /// The composer's typing path evaluates only the selected runtime, because
    /// that is the only verdict Send depends on. The provider dropdown still
    /// lists every runtime, so keeping the previous turn's verdicts for the
    /// others leaves the menu populated — briefly against older text — instead
    /// of having entries disappear until the full pass lands. Verdicts this
    /// snapshot *did* score always win, and a snapshot for a different task is
    /// ignored outright.
    func carryingForwardUnscoredCandidates(
        from previous: TaskRuntimeEligibilitySnapshot?
    ) -> TaskRuntimeEligibilitySnapshot {
        guard let previous, previous.taskID == taskID else { return self }
        var merged = previous.candidates
        for (runtime, candidate) in candidates {
            merged[runtime] = candidate
        }
        return TaskRuntimeEligibilitySnapshot(
            taskID: taskID,
            intent: intent,
            requestedRuntime: requestedRuntime,
            selectedRuntime: selectedRuntime,
            candidates: merged,
            launchBlock: launchBlock
        )
    }
}

@MainActor
enum TaskLaunchAdmissionService {
    typealias RuntimeProfileProvider = (
        AgentRuntimeID,
        AgentRuntimeLaunchSettings
    ) -> AgentRuntimeCapabilityProfile
    typealias RuntimeUsabilityProvider = (
        AgentRuntimeID,
        AgentRuntimeLaunchSettings
    ) -> Bool
    typealias HostControlBrokerAvailabilityProvider = () -> Bool

    /// Which runtimes a pass scores beyond the requested one.
    enum CandidateScoring: Equatable {
        /// Every candidate. The provider menu and runtime comparisons need it.
        case everyRuntime
        /// The others only when the requested runtime cannot launch. A
        /// snapshot always selects the requested runtime, so for an eligible
        /// one the other verdicts are never read; for a blocked one they name
        /// the runtime its launch block suggests. Each runtime scored re-reads
        /// the capability library and approval records from disk on the main
        /// actor: on a production store copy a send's launch made 42 such
        /// reads in 362 ms, against 7 in 60 ms for the requested runtime alone
        /// (2026-11-26, debug build, before any Keychain read).
        case othersOnlyWhenRequestedIsBlocked
    }

    static func evaluate(
        task: AgentTask,
        intent: TaskTurnIntentSnapshot,
        requestedRuntime: AgentRuntimeID,
        runtimeConfiguration: AgentRuntimeConfiguration,
        executionPolicy: AgentRuntimeExecutionPolicy,
        fallbackPermissionPolicy: PermissionPolicy,
        defaultPolicyLevelRaw: String,
        phase: RunPhase,
        candidateRuntimes: [AgentRuntimeID] = AgentRuntimeAdapterRegistry.runtimeIDs,
        secretStore: SecretStore = AdmissionMetadataSecretStore(),
        profile: RuntimeProfileProvider? = nil,
        isRuntimeUsable: @escaping RuntimeUsabilityProvider = { _, settings in
            !settings.executablePath.isEmpty
                && FileManager.default.isExecutableFile(atPath: settings.executablePath)
        },
        isHostControlBrokerAvailable: HostControlBrokerAvailabilityProvider = {
            HostControlBrokerReadiness.isAvailable()
        },
        scoring: CandidateScoring = .everyRuntime
    ) -> TaskRuntimeEligibilitySnapshot {
        let pass = AdmissionPass(
            task: task,
            intent: intent,
            requestedRuntime: requestedRuntime,
            runtimeConfiguration: runtimeConfiguration,
            executionPolicy: executionPolicy,
            fallbackPermissionPolicy: fallbackPermissionPolicy,
            defaultPolicyLevelRaw: defaultPolicyLevelRaw,
            phase: phase,
            candidateRuntimes: candidateRuntimes,
            secretStore: secretStore,
            profile: profile,
            isRuntimeUsable: isRuntimeUsable,
            isHostControlBrokerAvailable: isHostControlBrokerAvailable
        )
        var candidates: [AgentRuntimeID: TaskRuntimeAdmissionCandidate] = [:]
        // `runtimes` starts with the requested runtime.
        for runtime in pass.runtimes {
            let candidate = pass.candidate(for: runtime)
            candidates[runtime] = candidate
            if scoring == .othersOnlyWhenRequestedIsBlocked, runtime == requestedRuntime, candidate.isEligible {
                break
            }
        }
        return pass.snapshot(candidates: candidates)
    }

    /// One admission evaluation, split so it can be scored a runtime at a
    /// time. Each runtime costs roughly the same (about 85 ms on a large
    /// task, 2026-10-21 prod log), so scoring all six in one go held the main
    /// actor for half a second or more. `evaluate` scores them back to back;
    /// `evaluateIncrementally` hands the main actor back between them.
    @MainActor
    struct AdmissionPass {
        let task: AgentTask
        let intent: TaskTurnIntentSnapshot
        let requestedRuntime: AgentRuntimeID
        let runtimeConfiguration: AgentRuntimeConfiguration
        let executionPolicy: AgentRuntimeExecutionPolicy
        let fallbackPermissionPolicy: PermissionPolicy
        let defaultPolicyLevelRaw: String
        let phase: RunPhase
        let secretStore: SecretStore
        let profile: RuntimeProfileProvider?
        let isRuntimeUsable: RuntimeUsabilityProvider
        /// The requested runtime first, then the other candidates.
        let runtimes: [AgentRuntimeID]
        let environment: WorkspaceExecutionEnvironment
        let workspacePath: String
        let contextText: String
        let hostControlBrokerAvailable: Bool

        init(
            task: AgentTask,
            intent: TaskTurnIntentSnapshot,
            requestedRuntime: AgentRuntimeID,
            runtimeConfiguration: AgentRuntimeConfiguration,
            executionPolicy: AgentRuntimeExecutionPolicy,
            fallbackPermissionPolicy: PermissionPolicy,
            defaultPolicyLevelRaw: String,
            phase: RunPhase,
            candidateRuntimes: [AgentRuntimeID] = AgentRuntimeAdapterRegistry.runtimeIDs,
            secretStore: SecretStore = AdmissionMetadataSecretStore(),
            profile: RuntimeProfileProvider? = nil,
            isRuntimeUsable: @escaping RuntimeUsabilityProvider = { _, settings in
                !settings.executablePath.isEmpty
                    && FileManager.default.isExecutableFile(atPath: settings.executablePath)
            },
            isHostControlBrokerAvailable: HostControlBrokerAvailabilityProvider = {
                HostControlBrokerReadiness.isAvailable()
            }
        ) {
            self.task = task
            self.intent = intent
            self.requestedRuntime = requestedRuntime
            self.runtimeConfiguration = runtimeConfiguration
            self.executionPolicy = executionPolicy
            self.fallbackPermissionPolicy = fallbackPermissionPolicy
            self.defaultPolicyLevelRaw = defaultPolicyLevelRaw
            self.phase = phase
            self.secretStore = secretStore
            self.profile = profile
            self.isRuntimeUsable = isRuntimeUsable
            self.runtimes = TaskLaunchAdmissionService.uniqueRuntimes([requestedRuntime] + candidateRuntimes)
            self.environment = DockerExecutionPlanner.resolveEnvironment(for: task)
            self.workspacePath = TaskWorkspaceAccess(task: task).effectiveWorkspacePath
            self.contextText = intent.activationText
            self.hostControlBrokerAvailable = isHostControlBrokerAvailable()
        }

        /// Scores every runtime, calling `betweenRuntimes` after each one but
        /// the last. Returns nil, leaving the rest unscored, as soon as it
        /// answers false.
        ///
        /// `evaluate` reads the task, its workspace and the global catalog in
        /// one main-actor stretch, so its verdicts share one domain state.
        /// Here an edit can land during a yield (a capability enabled in
        /// another window, a connector saved), and the remaining runtimes
        /// would be scored against it. So a pass that saw any model it read
        /// change, or a save of the task's context, starts again. After `attempts` such
        /// passes it scores the rest in one stretch, as `evaluate` does,
        /// rather than never finishing.
        func evaluateIncrementally(
            betweenRuntimes: @MainActor () async -> Bool,
            attempts: Int = 3
        ) async -> TaskRuntimeEligibilitySnapshot? {
            for _ in 0..<max(attempts, 1) {
                // A composer projection is never inserted; its workspace is.
                let changes = AdmissionDomainChangeMonitor(
                    savesOf: task.modelContext ?? task.workspace?.modelContext
                )
                var candidates: [AgentRuntimeID: TaskRuntimeAdmissionCandidate] = [:]
                for (index, runtime) in runtimes.enumerated() {
                    if index > 0 {
                        guard await betweenRuntimes() else { return nil }
                        if changes.changed { break }
                    }
                    candidates[runtime] = changes.tracking { candidate(for: runtime) }
                }
                if !changes.changed, candidates.count == runtimes.count {
                    return snapshot(candidates: candidates)
                }
            }
            var candidates: [AgentRuntimeID: TaskRuntimeAdmissionCandidate] = [:]
            for runtime in runtimes {
                candidates[runtime] = candidate(for: runtime)
            }
            return snapshot(candidates: candidates)
        }

        func candidate(for runtime: AgentRuntimeID) -> TaskRuntimeAdmissionCandidate {
            let adapter = AgentRuntimeAdapterRegistry.adapter(for: runtime)
            let settings = adapter.launchSettings(configuration: runtimeConfiguration)
            let runtimeProfile = profile?(runtime, settings)
                ?? AgentRuntimeCapabilityProfileService.profile(for: runtime,
                    executablePath: settings.executablePath,
                    copilotCapabilities: executionPolicy.copilotCapabilities)
            let executionGrants = executionPolicy.permissionGrantsOverride ?? []
            let capabilitySnapshot = TaskCapabilityResolutionSnapshot.capture(
                for: task,
                providerLaunchContextText: contextText,
                additionalCredentialGrants: executionGrants,
                turnIntentSnapshot: intent,
                runtime: runtime,
                secretStore: secretStore
            )
            let requirements = TaskRuntimeRequirementSet.derive(
                task: task,
                capabilityResolutionSnapshot: capabilitySnapshot,
                executionEnvironment: environment,
                browserBridgeRequired: capabilitySnapshot.providerLaunch.requiresBrowserBridge
            )
            let runtimeGrants = PermissionBroker.sanitizeApprovedGrants(
                TaskRuntimePermissionGrants.approvedGrants(for: task, runtime: runtime)
                    + executionGrants
            )
            let effectivePermissionPolicy = TaskLaunchAdmissionService.candidatePermissionPolicy(
                task: task,
                runtime: runtime,
                fallbackPermissionPolicy: fallbackPermissionPolicy,
                defaultPolicyLevelRaw: defaultPolicyLevelRaw,
                executionPolicy: executionPolicy
            )
            let resourcePlan = TaskLaunchResourceResolver.resolve(
                task: task,
                runID: nil,
                runtime: runtime,
                phase: phase,
                prompt: contextText,
                contextText: contextText,
                workspacePath: workspacePath,
                executionEnvironment: environment,
                capabilityResolutionSnapshot: capabilitySnapshot,
                runtimePermissionGrants: runtimeGrants,
                permissionPolicy: effectivePermissionPolicy,
                workspaceAccess: executionPolicy.workspaceAccessOverride ?? .exclusive,
                connectorSecretStore: secretStore,
                precomputedRuntimeRequirements: requirements,
                runtimeCapabilityProfile: runtimeProfile
            )
            let transportIncompatibilities = TaskRuntimeCompatibilityService.incompatibilities(
                runtime: runtime,
                requirements: requirements,
                profile: runtimeProfile,
                isRuntimeUsable: isRuntimeUsable(runtime, settings),
                isHostControlBrokerAvailable: hostControlBrokerAvailable
            )
            let resourceIncompatibilities = resourcePlan.diagnostics.compactMap {
                $0.severity == .error
                    ? TaskRuntimeIncompatibility.invalidLaunchResourceContract(reason: $0.message)
                    : nil
            }
            let providerCapabilities = runtime == .copilotCLI
                ? executionPolicy.copilotCapabilities.map { AgentRuntimePolicyCapabilities(copilotCLI: $0) }
                    ?? adapter.policyCapabilities(executablePath: settings.executablePath)
                : adapter.policyCapabilities(executablePath: settings.executablePath)
            let manifest = AgentPolicyManifestService.compilePreflightManifest(
                task: task,
                runID: task.id,
                runtime: runtime,
                model: task.model,
                workspacePath: workspacePath,
                phase: phase,
                permissionPolicy: effectivePermissionPolicy,
                executionPolicy: executionPolicy,
                defaultPolicyLevelRaw: defaultPolicyLevelRaw,
                providerCapabilities: providerCapabilities,
                runtimeCapabilityProfile: runtimeProfile,
                contextText: contextText,
                capabilityResolutionSnapshot: capabilitySnapshot,
                launchResourcePlan: resourcePlan,
                precomputedRuntimeRequirements: requirements
            )
            let blockedPolicyDiagnostics = manifest.providerRender.diagnostics.filter {
                $0.severity == PolicyDiagnosticSeverity.blocked
            }
            let policyIncompatibilities = blockedPolicyDiagnostics.map {
                TaskRuntimeIncompatibility.policyBlocked(reason: $0.message)
            }
            let discoveryIncompatibilities: [TaskRuntimeIncompatibility]
            if runtime == .copilotCLI,
               !transportIncompatibilities.contains(.runtimeUnavailable),
               let reason = executionPolicy.copilotCapabilityResolution?.failureReason {
                discoveryIncompatibilities = [.policyBlocked(reason: reason)]
            } else { discoveryIncompatibilities = [] }
            let contract = LaunchResourceContract(plan: resourcePlan)
            return TaskRuntimeAdmissionCandidate(
                runtime: runtime,
                capabilityResolutionSnapshot: capabilitySnapshot,
                launchResourcePlan: resourcePlan,
                requirements: requirements,
                incompatibilities: discoveryIncompatibilities
                    + transportIncompatibilities
                    + resourceIncompatibilities
                    + policyIncompatibilities,
                policyDiagnostics: manifest.providerRender.diagnostics,
                runtimeEvidence: runtimeProfile.observedEvidence,
                contractDigest: TaskLaunchAdmissionService.contractDigest(
                    intent: intent,
                    snapshot: capabilitySnapshot,
                    contract: contract
                )
            )
        }

        func snapshot(
            candidates: [AgentRuntimeID: TaskRuntimeAdmissionCandidate]
        ) -> TaskRuntimeEligibilitySnapshot {
            let requestedCandidate = candidates[requestedRuntime]!
            let fallback = TaskLaunchAdmissionService.orderedFallbackRuntimes(
                requestedRuntime: requestedRuntime,
                defaultRuntime: runtimeConfiguration.defaultRuntimeID,
                candidates: runtimes
            ).first { candidates[$0]?.isEligible == true }
            let launchBlock: TaskRuntimeCompatibilityLaunchBlock?
            if requestedCandidate.isEligible {
                launchBlock = nil
            } else {
                launchBlock = TaskLaunchAdmissionService.makeLaunchBlock(
                    runtime: requestedRuntime,
                    candidate: requestedCandidate,
                    suggestedRuntime: fallback
                )
            }

            return TaskRuntimeEligibilitySnapshot(
                taskID: task.id,
                intent: intent,
                requestedRuntime: requestedRuntime,
                selectedRuntime: requestedRuntime,
                candidates: candidates,
                launchBlock: launchBlock
            )
        }
    }

    /// Notices when the domain state an incremental pass read has moved: a
    /// change to any observable model property read while scoring (SwiftData
    /// models are `Observable`), or a save of the context those models live
    /// in, which also covers inserts that no tracked read could see. Saves
    /// of other contexts are not this pass's state until merged, and would
    /// only restart it for nothing.
    private final class AdmissionDomainChangeMonitor: @unchecked Sendable {
        private let lock = NSLock()
        private var didChange = false
        private var saveObserver: NSObjectProtocol?

        init(savesOf context: ModelContext?) {
            guard let context else { return }
            saveObserver = NotificationCenter.default.addObserver(
                forName: ModelContext.didSave,
                object: context,
                queue: nil
            ) { [weak self] _ in
                self?.markChanged()
            }
        }

        deinit {
            if let saveObserver {
                NotificationCenter.default.removeObserver(saveObserver)
            }
        }

        var changed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return didChange
        }

        func tracking<Result>(_ body: () -> Result) -> Result {
            withObservationTracking(body) { [weak self] in
                self?.markChanged()
            }
        }

        private func markChanged() {
            lock.lock()
            didChange = true
            lock.unlock()
        }
    }

    private static func candidatePermissionPolicy(
        task: AgentTask,
        runtime: AgentRuntimeID,
        fallbackPermissionPolicy: PermissionPolicy,
        defaultPolicyLevelRaw: String,
        executionPolicy: AgentRuntimeExecutionPolicy
    ) -> PermissionPolicy {
        let resolution = TaskPolicyStore.resolve(
            for: task,
            globalDefaultLevel: AgentPolicyLevel.normalized(defaultPolicyLevelRaw),
            fallbackPermissionPolicy: fallbackPermissionPolicy,
            executionPolicy: executionPolicy
        )
        return ProviderPolicyModeResolver.permissionPolicy(
            for: resolution.policy,
            runtime: runtime
        )
    }

    private static func makeLaunchBlock(
        runtime: AgentRuntimeID,
        candidate: TaskRuntimeAdmissionCandidate,
        suggestedRuntime: AgentRuntimeID?
    ) -> TaskRuntimeCompatibilityLaunchBlock {
        let missing = candidate.incompatibilities.map(\.userFacingName)
        let reason = candidate.blockingReason ?? "the launch contract is incompatible"
        // An incompatibility whose cause is outside ASTRA carries its own
        // wording, because "cannot safely launch because <capability name>"
        // describes an ASTRA gap and this is not one.
        let phrasing = candidate.incompatibilities.compactMap {
            $0.launchBlockPhrasing(runtime: runtime, suggestedRuntime: suggestedRuntime)
        }.first
        let remediation = phrasing?.remediation
            ?? suggestedRuntime.map { "Switch to \($0.displayName)." }
            ?? candidate.policyDiagnostics.first(where: {
                $0.severity == PolicyDiagnosticSeverity.blocked
            })?.remediation
            ?? "Choose a runtime that supports this turn's ASTRA capability and policy contract."
        return TaskRuntimeCompatibilityLaunchBlock(
            stopReason: TaskRuntimeCompatibilityService.stopReason(
                for: runtime,
                incompatibilities: candidate.incompatibilities
            ),
            title: "Selected runtime is incompatible with this turn",
            message: phrasing?.message
                ?? "\(runtime.displayName) cannot safely launch because \(reason)",
            remediation: remediation,
            missingCapabilities: missing.isEmpty ? [reason] : missing,
            suggestedRuntime: suggestedRuntime
        )
    }

    private static func orderedFallbackRuntimes(
        requestedRuntime: AgentRuntimeID,
        defaultRuntime: AgentRuntimeID,
        candidates: [AgentRuntimeID]
    ) -> [AgentRuntimeID] {
        uniqueRuntimes(
            [defaultRuntime, .codexCLI, .claudeCode, .copilotCLI] + candidates
        ).filter { $0 != requestedRuntime }
    }

    private static func uniqueRuntimes(_ values: [AgentRuntimeID]) -> [AgentRuntimeID] {
        var seen: Set<AgentRuntimeID> = []
        return values.filter { seen.insert($0).inserted }
    }

    private struct DigestPayload: Codable {
        let acceptedTurn: String
        let inheritedTurn: String?
        let runtime: String
        let skillIDs: [String]
        let connectorIDs: [String]
        let localToolIDs: [String]
        let resourceIDs: [String]
    }

    private static func contractDigest(
        intent: TaskTurnIntentSnapshot,
        snapshot: TaskCapabilityResolutionSnapshot,
        contract: LaunchResourceContract
    ) -> String {
        let payload = DigestPayload(
            acceptedTurn: intent.acceptedTurn,
            inheritedTurn: intent.inheritedTurn,
            runtime: contract.runtime,
            skillIDs: snapshot.providerLaunch.behaviorSkills
                .map { $0.id.uuidString }
                .sorted(),
            connectorIDs: snapshot.providerLaunch.connectors
                .map { $0.id.uuidString }
                .sorted(),
            localToolIDs: snapshot.providerLaunch.localTools
                .map { $0.id.uuidString }
                .sorted(),
            resourceIDs: contract.resources.map(\.id).sorted()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(payload)) ?? Data()
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private struct AdmissionMetadataSecretStore: SecretStore {
    func load(key _: String, entityID _: String) -> String? {
        "__ASTRA_CREDENTIAL_PRESENT__"
    }

    func save(key _: String, value _: String, entityID _: String, label _: String?) -> Bool {
        false
    }

    func delete(key _: String, entityID _: String) -> Bool {
        false
    }

    func deleteAll(entityID _: String) {}

    func exists(key _: String, entityID _: String) -> Bool {
        true
    }
}
