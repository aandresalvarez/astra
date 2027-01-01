import SwiftData

/// V14 moves the remembered per-task canvas selection out of a global
/// UserDefaults JSON dictionary and onto AgentTask. The optional scalar makes
/// this an additive lightweight migration and ties deletion to the task row.
public enum ASTRASchemaV14: VersionedSchema {
    public static var versionIdentifier = Schema.Version(14, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV14Models.Workspace.self,
            ASTRASchemaV14Models.AgentTask.self,
            ASTRASchemaV14Models.TaskRun.self,
            ASTRASchemaV14Models.TaskEvent.self,
            ASTRASchemaV14Models.Artifact.self,
            ASTRASchemaV14Models.Skill.self,
            ASTRASchemaV14Models.Connector.self,
            ASTRASchemaV14Models.LocalTool.self,
            ASTRASchemaV14Models.TaskTemplate.self,
            ASTRASchemaV14Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self
        ]
    }
}

/// V15 adds durable turn-admission requests. The append-only user message is
/// persisted before worker/resource admission so it cannot disappear while
/// waiting for a shared workspace lock.
public enum ASTRASchemaV15: VersionedSchema {
    public static var versionIdentifier = Schema.Version(15, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV14Models.Workspace.self,
            ASTRASchemaV14Models.AgentTask.self,
            ASTRASchemaV14Models.TaskRun.self,
            ASTRASchemaV14Models.TaskEvent.self,
            ASTRASchemaV14Models.Artifact.self,
            ASTRASchemaV14Models.Skill.self,
            ASTRASchemaV14Models.Connector.self,
            ASTRASchemaV14Models.LocalTool.self,
            ASTRASchemaV14Models.TaskTemplate.self,
            ASTRASchemaV14Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            ASTRASchemaV15Models.TaskTurnRequest.self
        ]
    }
}

/// V16 generalizes durable turn admission into one execution-request contract
/// shared by initial runs, follow-ups, retries, schedules, and plan steps.
public enum ASTRASchemaV16: VersionedSchema {
    public static var versionIdentifier = Schema.Version(16, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV14Models.Workspace.self,
            ASTRASchemaV14Models.AgentTask.self,
            ASTRASchemaV14Models.TaskRun.self,
            ASTRASchemaV14Models.TaskEvent.self,
            ASTRASchemaV14Models.Artifact.self,
            ASTRASchemaV14Models.Skill.self,
            ASTRASchemaV14Models.Connector.self,
            ASTRASchemaV14Models.LocalTool.self,
            ASTRASchemaV14Models.TaskTemplate.self,
            ASTRASchemaV14Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            TaskTurnRequest.self
        ]
    }
}

/// V17 persists whether a run's output carries run-protocol markers, so plan
/// recovery can select candidate runs from a 1-byte column instead of
/// LIKE-scanning every run's output blob. The flag is optional: `nil` marks a
/// pre-V17 row that has never been scanned, which keeps the additive stage
/// lightweight and keeps recovery correct before the backfill lands.
///
/// V18 adds `AgentTask` fields for V19, so V17 now points at
/// `ASTRASchemaV17Models`'s frozen relationship closure instead of the live
/// classes it originally referenced — see that file's header for why the
/// whole closure freezes together. Never edit these in place.
public enum ASTRASchemaV17: VersionedSchema {
    public static var versionIdentifier = Schema.Version(17, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV17Models.Workspace.self,
            ASTRASchemaV17Models.AgentTask.self,
            ASTRASchemaV17Models.TaskRun.self,
            ASTRASchemaV17Models.TaskEvent.self,
            ASTRASchemaV17Models.Artifact.self,
            ASTRASchemaV17Models.Skill.self,
            ASTRASchemaV17Models.Connector.self,
            ASTRASchemaV17Models.LocalTool.self,
            ASTRASchemaV17Models.TaskTemplate.self,
            ASTRASchemaV17Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            TaskTurnRequest.self
        ]
    }
}

/// V18 adds `AgentTask.reasoningEffort`. Its relationship-connected model
/// graph is frozen to the shape shipped in production; never point this schema
/// back at live models or add fields to it in place.
public enum ASTRASchemaV18: VersionedSchema {
    public static var versionIdentifier = Schema.Version(18, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV18Models.Workspace.self,
            ASTRASchemaV18Models.AgentTask.self,
            ASTRASchemaV18Models.TaskRun.self,
            ASTRASchemaV18Models.TaskEvent.self,
            ASTRASchemaV18Models.Artifact.self,
            ASTRASchemaV18Models.Skill.self,
            ASTRASchemaV18Models.Connector.self,
            ASTRASchemaV18Models.LocalTool.self,
            ASTRASchemaV18Models.TaskTemplate.self,
            ASTRASchemaV18Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            TaskTurnRequest.self
        ]
    }
}

/// V19 adds `TaskSchedule.reasoningEffort`, the scheduled-task twin of the
/// task field introduced in V18. Its relationship-connected graph is frozen to
/// the shape shipped in production (`ASTRASchemaV19Models`); never point this
/// schema back at live models or add fields to it in place.
public enum ASTRASchemaV19: VersionedSchema {
    public static var versionIdentifier = Schema.Version(19, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV19Models.Workspace.self,
            ASTRASchemaV19Models.AgentTask.self,
            ASTRASchemaV19Models.TaskRun.self,
            ASTRASchemaV19Models.TaskEvent.self,
            ASTRASchemaV19Models.Artifact.self,
            ASTRASchemaV19Models.Skill.self,
            ASTRASchemaV19Models.Connector.self,
            ASTRASchemaV19Models.LocalTool.self,
            ASTRASchemaV19Models.TaskTemplate.self,
            ASTRASchemaV19Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            TaskTurnRequest.self
        ]
    }
}

/// Original V20 Dev format, frozen before the plugin activation migration.
public enum ASTRASchemaV20: VersionedSchema {
    public static var versionIdentifier = Schema.Version(20, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV20Models.Workspace.self,
            ASTRASchemaV20Models.AgentTask.self,
            ASTRASchemaV20Models.TaskRun.self,
            ASTRASchemaV20Models.TaskEvent.self,
            ASTRASchemaV20Models.Artifact.self,
            ASTRASchemaV20Models.Skill.self,
            ASTRASchemaV20Models.Connector.self,
            ASTRASchemaV20Models.LocalTool.self,
            ASTRASchemaV20Models.TaskTemplate.self,
            ASTRASchemaV20Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            TaskTurnRequest.self
        ]
    }
}

/// Plugins 2.0: additive activations and account bindings, after original V20.
/// Its relationship-connected graph is frozen to the shape shipped in
/// production (`ASTRASchemaV21Models`); never point this schema back at live
/// models or add fields to it in place.
public enum ASTRASchemaV21: VersionedSchema {
    public static var versionIdentifier = Schema.Version(21, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV21Models.Workspace.self,
            ASTRASchemaV21Models.AgentTask.self,
            ASTRASchemaV21Models.TaskRun.self,
            ASTRASchemaV21Models.TaskEvent.self,
            ASTRASchemaV21Models.Artifact.self,
            ASTRASchemaV21Models.Skill.self,
            ASTRASchemaV21Models.Connector.self,
            ASTRASchemaV21Models.LocalTool.self,
            ASTRASchemaV21Models.TaskTemplate.self,
            ASTRASchemaV21Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            TaskTurnRequest.self,
            ASTRASchemaV21Models.PluginActivation.self,
            ASTRASchemaV21Models.AccountBinding.self,
            PluginOperationReceipt.self
        ]
    }
}

/// V22 takes the `events` list off `AgentTask`. An event still points at its
/// task, through the same column and index, so the stage is lightweight and
/// rewrites no row. What the list did besides holding rows now lives in
/// `TaskEventOwnership`. Its relationship-connected graph is frozen to the shape
/// shipped in production (`ASTRASchemaV22Models`); never point this schema back
/// at live models or add fields to it in place.
public enum ASTRASchemaV22: VersionedSchema {
    public static var versionIdentifier = Schema.Version(22, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            ASTRASchemaV22Models.Workspace.self,
            ASTRASchemaV22Models.AgentTask.self,
            ASTRASchemaV22Models.TaskRun.self,
            ASTRASchemaV22Models.TaskEvent.self,
            ASTRASchemaV22Models.Artifact.self,
            ASTRASchemaV22Models.Skill.self,
            ASTRASchemaV22Models.Connector.self,
            ASTRASchemaV22Models.LocalTool.self,
            ASTRASchemaV22Models.TaskTemplate.self,
            ASTRASchemaV22Models.TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            TaskTurnRequest.self,
            ASTRASchemaV22Models.PluginActivation.self,
            ASTRASchemaV22Models.AccountBinding.self,
            PluginOperationReceipt.self
        ]
    }
}

/// V23 lets a workspace be archived, and keeps the letters and the color that a
/// person chose for it. Three optional fields on `Workspace`, so the stage is
/// lightweight and rewrites no row: a nil `archivedAt` is a workspace in use,
/// and nil letters or color come from its name and id, as before.
public enum ASTRASchemaV23: VersionedSchema {
    public static var versionIdentifier = Schema.Version(23, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            Workspace.self,
            AgentTask.self,
            TaskRun.self,
            TaskEvent.self,
            Artifact.self,
            Skill.self,
            Connector.self,
            LocalTool.self,
            TaskTemplate.self,
            TaskSchedule.self,
            WorkspaceApp.self,
            WorkspaceAppRun.self,
            WorkspaceAppRunEvent.self,
            WorkspaceAppDependencyBinding.self,
            WorkspaceAppAutomationState.self,
            GoogleOAuthAccountProfile.self,
            FeedbackReport.self,
            PersistentStoreMigrationRecord.self,
            TaskTurnRequest.self,
            PluginActivation.self,
            AccountBinding.self,
            PluginOperationReceipt.self
        ]
    }
}

public enum ASTRASchema {
    /// The newest durable store schema this binary can read and write.
    /// Keep startup compatibility checks derived from this single owner.
    public static let currentVersion = 23

    public static var current: Schema {
        TaskEventOwnership.activate()
        return Schema(versionedSchema: ASTRASchemaV23.self)
    }
}
