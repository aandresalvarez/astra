import Foundation
import ASTRACore
import ASTRAModels

struct AgentRuntimeExecutionPolicy: Equatable {
    var permissionPolicyOverride: PermissionPolicy?
    var allowedToolsOverride: [String]?
    var permissionGrantsOverride: [PermissionGrant]?
    var providerRenderOverride: ProviderPolicyRender?
    /// Immutable request-time configuration. This is intentionally process
    /// local: it is supplied by the durable request snapshot and is never
    /// written back to the editable AgentTask model.
    var launchSnapshot: AgentTaskLaunchSnapshot?
    /// Immutable current-turn intent captured by the durable request.
    var turnIntentSnapshot: TaskTurnIntentSnapshot?
    /// The workspace access actually admitted by the queue. This process-local
    /// value keeps runtime mounts and grants aligned with the acquired lease
    /// when an explicitly disabled sandbox upgrades a legacy shared claim to
    /// exclusive serialization.
    var admittedResourceClaims: [TaskResourceLockClaim]?
    var workspaceAccessOverride: TaskExecutionResourceAccess?
    /// The persisted sandbox setting observed when the queue began resource
    /// admission. A run must use the same value at launch so a concurrent
    /// settings toggle cannot leave a shared lease without its read-only
    /// boundary or turn an Off admission into hidden confinement.
    var sandboxEnforcementSnapshot: ExecutionSandboxEnforcement?
    /// The capability profile the launch resolved from the runtime's own
    /// executable, carried so everything that *describes* the run to the agent
    /// agrees with what the launch actually attaches. The static profile table
    /// is a guess about the installed Copilot binary; this is the answer.
    var copilotCapabilityResolution: CopilotCapabilityResolution?
    var copilotCapabilities: CopilotCLICapabilities? {
        get { copilotCapabilityResolution?.capabilities }
        set { copilotCapabilityResolution = newValue.map(CopilotCapabilityResolution.answered) }
    }
    var runtimeCapabilityProfile: AgentRuntimeCapabilityProfile?
    /// Provider turns an earlier attempt of the same run already spent. Process
    /// local: a re-run's monitor starts its turn counter at zero, so the task's
    /// turn ceiling is reduced by this much to keep it a ceiling on the whole run.
    var providerTurnsAlreadyUsed = 0
    var recoveryAllowance: RuntimeRecoveryLimits?
    /// Provider tokens an earlier attempt of the same run already spent, taken off the
    /// token budget the re-run's monitor enforces for the same reason.
    var providerTokensAlreadyUsed = 0
    /// Usage earlier runs of the same provider session already recorded in its current accounting
    /// epoch, which the resumed launch's stream reports again as part of the session's cumulative total.
    var providerSessionUsageBaseline = ProviderSessionUsageBaseline.zero
    /// The run follows up a request the task already met, so it does not owe
    /// the original deliverable (`TaskDeliverableExpectation`). Process local:
    /// the worker resolves it once the run is bound to its source event, and
    /// the prompt and the restricted-mode Write bootstrap read it so the
    /// provider is not told or authorized to rewrite a delivered file.
    var followsUpDeliveredRequest = false
    /// The SSH route the launch resolved once (`RemoteWorkspaceSSHRoute`).
    /// Process local: the prompt, the broker environment, and the run
    /// resource manifest all read it from here instead of deciding again.
    var remoteSSHRoute: RemoteWorkspaceSSHRoute?
    /// The local Docker endpoint the launch's image check ran against.
    /// Process local: the workspace tool is pointed at it so it reaches the
    /// daemon that was checked. Nil outside a container launch.
    var localDockerEndpoint: String?

    static let `default` = AgentRuntimeExecutionPolicy()

    init(
        permissionPolicyOverride: PermissionPolicy? = nil,
        allowedToolsOverride: [String]? = nil,
        permissionGrantsOverride: [PermissionGrant]? = nil,
        providerRenderOverride: ProviderPolicyRender? = nil,
        launchSnapshot: AgentTaskLaunchSnapshot? = nil,
        turnIntentSnapshot: TaskTurnIntentSnapshot? = nil,
        workspaceAccessOverride: TaskExecutionResourceAccess? = nil,
        sandboxEnforcementSnapshot: ExecutionSandboxEnforcement? = nil,
        runtimeCapabilityProfile: AgentRuntimeCapabilityProfile? = nil
    ) {
        self.permissionPolicyOverride = permissionPolicyOverride
        self.allowedToolsOverride = allowedToolsOverride
        self.permissionGrantsOverride = permissionGrantsOverride
        self.providerRenderOverride = providerRenderOverride
        self.launchSnapshot = launchSnapshot
        self.turnIntentSnapshot = turnIntentSnapshot
        self.workspaceAccessOverride = workspaceAccessOverride
        self.sandboxEnforcementSnapshot = sandboxEnforcementSnapshot
        self.runtimeCapabilityProfile = runtimeCapabilityProfile
    }

    func permissionPolicy(default defaultPolicy: PermissionPolicy) -> PermissionPolicy {
        permissionPolicyOverride ?? defaultPolicy
    }

    func allowedTools(default defaultTools: [String]) -> [String] {
        allowedToolsOverride ?? defaultTools
    }

    func applyingProviderRender(_ render: ProviderPolicyRender) -> AgentRuntimeExecutionPolicy {
        var rendered = AgentRuntimeExecutionPolicy(
            permissionPolicyOverride: PermissionPolicy(providerMode: render.permissionMode),
            allowedToolsOverride: render.allowedTools,
            permissionGrantsOverride: permissionGrantsOverride,
            providerRenderOverride: render,
            launchSnapshot: launchSnapshot,
            turnIntentSnapshot: turnIntentSnapshot,
            workspaceAccessOverride: workspaceAccessOverride,
            sandboxEnforcementSnapshot: sandboxEnforcementSnapshot,
            runtimeCapabilityProfile: runtimeCapabilityProfile
        )
        // The adapters read it again at the real launch to withhold the
        // Write bootstrap; dropping it here re-granted Write.
        rendered.admittedResourceClaims = admittedResourceClaims
        rendered.copilotCapabilityResolution = copilotCapabilityResolution
        rendered.followsUpDeliveredRequest = followsUpDeliveredRequest
        rendered.remoteSSHRoute = remoteSSHRoute
        rendered.localDockerEndpoint = localDockerEndpoint
        return rendered
    }

    func withLaunchSnapshot(_ snapshot: AgentTaskLaunchSnapshot?) -> AgentRuntimeExecutionPolicy {
        var copy = self
        copy.launchSnapshot = snapshot
        return copy
    }

    func withRuntimeCapabilityProfile(_ profile: AgentRuntimeCapabilityProfile?) -> AgentRuntimeExecutionPolicy {
        var copy = self
        copy.runtimeCapabilityProfile = profile
        return copy
    }

    func withRemoteSSHRoute(_ route: RemoteWorkspaceSSHRoute?) -> AgentRuntimeExecutionPolicy {
        var copy = self
        copy.remoteSSHRoute = route
        return copy
    }

    func withTurnIntentSnapshot(_ snapshot: TaskTurnIntentSnapshot?) -> AgentRuntimeExecutionPolicy {
        var copy = self
        copy.turnIntentSnapshot = snapshot
        return copy
    }

    func withResourceAdmission(
        workspaceAccess: TaskExecutionResourceAccess?,
        sandboxEnforcement: ExecutionSandboxEnforcement?,
        claims: [TaskResourceLockClaim]? = nil
    ) -> AgentRuntimeExecutionPolicy {
        var copy = self
        copy.admittedResourceClaims = claims
        copy.workspaceAccessOverride = workspaceAccess
        copy.sandboxEnforcementSnapshot = sandboxEnforcement
        return copy
    }

    func withResourceAdmission(
        from source: AgentRuntimeExecutionPolicy
    ) -> AgentRuntimeExecutionPolicy {
        withResourceAdmission(
            workspaceAccess: source.workspaceAccessOverride,
            sandboxEnforcement: source.sandboxEnforcementSnapshot,
            claims: source.admittedResourceClaims
        )
    }

    /// A continuation adds its approved authority to the plan's tools without
    /// replacing the plan's permission policy or making grants task-scoped.
    func addingRuntimePermissions(from source: AgentRuntimeExecutionPolicy) -> AgentRuntimeExecutionPolicy {
        var copy = self
        if let tools = source.allowedToolsOverride {
            copy.allowedToolsOverride = Array(Set((allowedToolsOverride ?? []) + tools)).sorted()
        }
        if let grants = source.permissionGrantsOverride {
            var seen = Set<PermissionGrant>()
            copy.permissionGrantsOverride = ((permissionGrantsOverride ?? []) + grants)
                .filter { seen.insert($0).inserted }
        }
        return copy
    }

    static func approvedPlan(
        runtime _: AgentRuntimeID,
        currentPermissionPolicy: PermissionPolicy,
        allowedTools: [String]
    ) -> AgentRuntimeExecutionPolicy {
        AgentRuntimeExecutionPolicy(
            permissionPolicyOverride: currentPermissionPolicy,
            allowedToolsOverride: allowedTools,
            permissionGrantsOverride: nil,
            providerRenderOverride: nil
        )
    }

    /// A one-run approval is *additive authority* and carries no permission
    /// policy of its own.
    ///
    /// This used to hardcode `.restricted`, reasoning that granting specific
    /// tools must never relax the enforcement tier. It doesn't relax anything —
    /// but it did silently *tighten* it, and that is what broke: approving one
    /// credential prompt on an Auto-mode task set a non-autonomous override,
    /// which `TaskPolicyStore.resolve` then read as a cap and downgraded the run
    /// to `review`, which re-enabled the brokered enforcement tier the user had
    /// deliberately switched off. The user said yes to one thing and lost Auto
    /// for the whole run.
    ///
    /// Leaving the override nil is the honest encoding: the approval adds
    /// `allowedTools` and `grants`, and the run keeps whatever level the task,
    /// workspace, or global default already resolved to. It cannot widen the
    /// baseline (there is no override to widen it with) and it cannot narrow it.
    static func approvedRuntimePermission(
        runtime _: AgentRuntimeID,
        allowedTools: [String],
        grants: [PermissionGrant] = []
    ) -> AgentRuntimeExecutionPolicy {
        AgentRuntimeExecutionPolicy(
            permissionPolicyOverride: nil,
            allowedToolsOverride: allowedTools,
            permissionGrantsOverride: grants,
            providerRenderOverride: nil
        )
    }
}

enum AgentRuntimeProviderLaunchPolicy {
    static func mode(
        runtime: AgentRuntimeID,
        effectiveProviderMode: ProviderPermissionMode,
        executionEnvironment: WorkspaceExecutionEnvironment
    ) -> ProviderPermissionMode {
        // Single source of truth for the Copilot+Docker autonomous→restricted
        // clamp lives in ProviderPolicyModeResolver so the launch-time path and
        // the policy-render path cannot diverge.
        ProviderPolicyModeResolver.applyingRuntimeExecutionClamp(
            effectiveProviderMode,
            runtime: runtime,
            executionEnvironment: executionEnvironment
        )
    }

    static func permissionPolicy(
        runtime: AgentRuntimeID,
        effectivePermissionPolicy: PermissionPolicy,
        executionEnvironment: WorkspaceExecutionEnvironment
    ) -> PermissionPolicy {
        PermissionPolicy(providerMode: mode(
            runtime: runtime,
            effectiveProviderMode: effectivePermissionPolicy.providerPermissionMode,
            executionEnvironment: executionEnvironment
        ))
    }
}
