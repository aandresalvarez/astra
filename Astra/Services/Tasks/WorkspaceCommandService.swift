import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

enum WorkspaceCommandService {
    enum TemplateExecutionError: LocalizedError {
        case consultationRequiresWork

        var errorDescription: String? {
            "Choose Work to run a template. Consult is for questions about the workspace."
        }
    }

    static func requireTemplateWork(consultation: Bool) throws {
        if consultation { throw TemplateExecutionError.consultationRequiresWork }
    }

    typealias InitialExecutionSubmitter = @MainActor (
        AgentTask,
        ModelContext
    ) -> Result<ExecutionRequestSubmissionService.Submission, ExecutionRequestSubmissionService.SubmissionError>

    struct TemplateTaskCreation {
        let mainTask: AgentTask
        let beforeTask: AgentTask?
        let initialRequestSubmitted: Bool
        /// True when the conversation's checkout was reserved by cleanup, so
        /// nothing was created rather than running in another checkout.
        var checkoutUnavailable = false
    }

    @discardableResult
    @MainActor
    static func createSkill(
        name: String,
        behaviorInstructions: String,
        allowedTools: [String],
        disallowedTools: [String] = [],
        workspace: Workspace,
        modelContext: ModelContext,
        source: String
    ) -> Skill {
        let skill = Skill(
            name: name,
            allowedTools: allowedTools.isEmpty ? Skill.defaultAllowed : allowedTools,
            disallowedTools: disallowedTools,
            behaviorInstructions: behaviorInstructions
        )
        skill.workspace = workspace
        modelContext.insert(skill)
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
        AppLogger.audit(.skillCreated, category: "UI", fields: [
            "source": source,
            "workspace_id": workspace.id.uuidString,
            "allowed_tools_count": String(skill.allowedTools.count)
        ])
        return skill
    }

    @discardableResult
    @MainActor
    static func createTool(
        name: String,
        toolType: String,
        command: String,
        description: String,
        workspace: Workspace,
        modelContext: ModelContext,
        source: String
    ) -> LocalTool {
        let tool = LocalTool(name: name)
        tool.toolType = toolType
        tool.command = command
        tool.toolDescription = description
        tool.icon = LocalTool.iconForType(toolType)
        tool.workspace = workspace
        modelContext.insert(tool)
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
        AppLogger.audit(.localToolCreated, category: "UI", fields: [
            "source": source,
            "workspace_id": workspace.id.uuidString,
            "tool_type": toolType
        ])
        return tool
    }

    @discardableResult
    @MainActor
    static func createConnector(
        name: String,
        serviceType: String,
        baseURL: String,
        authMethod: String,
        credentials: [String: String],
        workspace: Workspace,
        modelContext: ModelContext,
        allowCredentialUserInteraction: Bool = false,
        source: String
    ) -> (connector: Connector, failedCredentialKeys: [String], credentialRejections: [String]) {
        let connector = Connector(
            name: name,
            serviceType: serviceType,
            icon: connectorIcon(for: serviceType),
            baseURL: baseURL,
            authMethod: authMethod
        )
        connector.workspace = workspace
        // Insert before writing credentials so the row has a ModelContext:
        // `Connector.saveCredentialChecked`'s cross-service reuse check needs
        // to see the rest of the store, and silently degrades to "not
        // performed" on a detached row. This path takes an arbitrary
        // key/value dictionary straight from an agent-authored command, so it
        // is the one that most needs the check.
        modelContext.insert(connector)
        var failedCredentialKeys: [String] = []
        var rejectedCredentials: [(key: String, verdict: ConnectorCredentialAdmissionVerdict)] = []
        for (key, value) in credentials {
            let outcome = connector.saveCredentialChecked(
                key: key,
                value: value,
                allowUserInteraction: allowCredentialUserInteraction
            )
            if !outcome.isSaved {
                failedCredentialKeys.append(key)
                if let verdict = outcome.rejection {
                    rejectedCredentials.append((key: key.uppercased(), verdict: verdict))
                }
            }
        }
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
        AppLogger.audit(.connectorCreated, category: "UI", fields: [
            "source": source,
            "workspace_id": workspace.id.uuidString,
            "service_type": serviceType,
            "credential_count": String(credentials.count),
            "failed_credential_count": String(failedCredentialKeys.count),
            "rejected_credential_count": String(rejectedCredentials.count),
            "rejection_reasons": rejectedCredentials.map(\.verdict.auditReason).sorted().joined(separator: ",")
        ])
        let credentialRejections = rejectedCredentials.compactMap { $0.verdict.message(forKey: $0.key) }
        return (connector, failedCredentialKeys, credentialRejections)
    }

    @discardableResult
    @MainActor
    static func createTemplateTasks(
        template: TaskTemplate,
        taskTitle: String,
        variables: [String: String],
        selectedSkills: [Skill],
        defaultModel: String,
        defaultRuntimeID: String,
        workspace: Workspace,
        modelContext: ModelContext,
        source: String,
        consultation: Bool,
        checkoutSource: AgentTask? = nil,
        submitInitial: InitialExecutionSubmitter = { task, context in
            ExecutionRequestSubmissionService.submitInitial(for: task, into: context)
        }
    ) throws -> TemplateTaskCreation {
        // Composer intent is independent from the checkout being inherited.
        // Reject before constructing tasks, copying pins, or submitting work.
        try requireTemplateWork(consultation: consultation)
        // The tasks run in the checkout of the conversation that chose the
        // template, including its worktree; the after phase inherits it when
        // it is chained.
        let checkoutSource = checkoutSource?.workspace?.id == workspace.id ? checkoutSource : nil
        // Set when the checkout is reserved by cleanup: the tasks are then
        // dropped, never run in the workspace default instead.
        var checkoutRefused = false
        func inheritCheckout(_ task: AgentTask) {
            guard let checkoutSource else { return }
            switch TaskWorktreeBinding.inheritCheckout(from: checkoutSource, into: task) {
            case .refused: checkoutRefused = true
            case .inherited(let binding): if let binding { modelContext.insert(binding) }
            }
        }
        let runtime = AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: defaultRuntimeID)
        let normalizedDefaultModel = RuntimeModelAvailability.normalizedModel(
            defaultModel,
            for: runtime
        )
        let mainGoal = template.resolveGoal(template.mainGoal, with: variables)
        let mainModel = RuntimeModelAvailability.normalizedModel(
            template.mainModel.isEmpty ? normalizedDefaultModel : template.mainModel,
            for: runtime
        )
        let mainTask = AgentTask(
            title: taskTitle,
            goal: mainGoal,
            workspace: workspace,
            tokenBudget: template.mainBudget,
            model: mainModel,
            runtime: runtime
        )
        let mainTaskInitialState = TaskStateMachine.snapshot(mainTask)
        let mainTaskInitialUpdatedAt = mainTask.updatedAt
        let mainTaskInitialUnreadAt = mainTask.unreadAt
        TaskStateMachine.enqueueFromWorkspaceCommand(mainTask, modelContext: modelContext)
        mainTask.templateID = template.id
        mainTask.templateHooksJSON = template.hooksJSON
        mainTask.skills = AgentTask.storableSkills(skills(for: template, selectedSkills: selectedSkills, in: workspace), in: mainTask.workspace)
        TaskCapabilitySnapshotter.capture(for: mainTask)

        if template.hasAfterPhase {
            let afterGoal = template.resolveGoal(template.afterGoal, with: variables)
            mainTask.chainedGoal = template.passContextToAfter
                ? "Previous task output will be provided as context.\n\n" + afterGoal
                : afterGoal
        }

        var beforeTask: AgentTask?
        var runnableInitialState = mainTaskInitialState
        var runnableInitialUpdatedAt = mainTaskInitialUpdatedAt
        var runnableInitialUnreadAt = mainTaskInitialUnreadAt
        if template.hasBeforePhase {
            let beforeGoal = template.resolveGoal(template.beforeGoal, with: variables)
            let beforeModel = RuntimeModelAvailability.normalizedModel(
                template.beforeModel.isEmpty ? normalizedDefaultModel : template.beforeModel,
                for: runtime
            )
            let task = AgentTask(
                title: "\(taskTitle) — Before",
                goal: beforeGoal,
                workspace: workspace,
                tokenBudget: template.beforeBudget,
                model: beforeModel,
                runtime: runtime
            )
            runnableInitialState = TaskStateMachine.snapshot(task)
            runnableInitialUpdatedAt = task.updatedAt
            runnableInitialUnreadAt = task.unreadAt
            TaskStateMachine.enqueueFromWorkspaceCommand(task, modelContext: modelContext)
            task.templateID = template.id
            task.templateHooksJSON = template.hooksJSON
            task.skills = mainTask.skills
            TaskCapabilitySnapshotter.capture(for: task)

            let chainedMainGoal = template.passContextToMain
                ? "Previous task output will be provided as context.\n\n" + mainGoal
                : mainGoal
            task.chainedGoal = chainedMainGoal
            modelContext.insert(task)
            inheritCheckout(task)
            mainTask.chainedFromID = task.id
            TaskStateMachine.restoreDraftForEditing(mainTask, modelContext: modelContext)
            beforeTask = task
        }

        modelContext.insert(mainTask)
        inheritCheckout(mainTask)
        guard !checkoutRefused else {
            for task in [beforeTask, mainTask].compactMap({ $0 }) where !TaskEventOwnership.delete(task, in: modelContext) {
                TaskStateMachine.failUnsubmittedTask(task, modelContext: modelContext)
            }
            AppLogger.audit(.taskFailed, category: "UI", taskID: mainTask.id, fields: [
                "operation": "template_task_creation", "reason": "checkout_reserved"
            ], level: .error)
            return TemplateTaskCreation(
                mainTask: mainTask, beforeTask: beforeTask, initialRequestSubmitted: false, checkoutUnavailable: true
            )
        }
        let runnableTask = beforeTask ?? mainTask
        guard case .success = submitInitial(runnableTask, modelContext) else {
            TaskStateMachine.restoreExecutionSubmissionFailure(
                runnableTask,
                snapshot: runnableInitialState,
                modelContext: modelContext,
                at: runnableInitialUpdatedAt
            )
            runnableTask.updatedAt = runnableInitialUpdatedAt
            runnableTask.unreadAt = runnableInitialUnreadAt
            AppLogger.audit(.taskFailed, category: "UI", taskID: runnableTask.id, fields: [
                "operation": "template_execution_submission"
            ], level: .error)
            return TemplateTaskCreation(
                mainTask: mainTask,
                beforeTask: beforeTask,
                initialRequestSubmitted: false
            )
        }
        AppLogger.audit(.taskCreated, category: "UI", taskID: mainTask.id, fields: [
            "source": source,
            "workspace_id": workspace.id.uuidString,
            "template_id": template.id.uuidString
        ])
        return TemplateTaskCreation(
            mainTask: mainTask,
            beforeTask: beforeTask,
            initialRequestSubmitted: true
        )
    }

    static func connectorIcon(for serviceType: String) -> String {
        switch serviceType {
        case "jira": "list.bullet.rectangle"
        case "github": "cat"
        case "slack": "number"
        case "database": "cylinder"
        case "rest_api": "arrow.left.arrow.right"
        case "confluence": "book"
        default: "bolt.horizontal.circle"
        }
    }

    /// The template's defaults out of the composer's selection, or all of the
    /// selection when it names none. The composer does not offer a row
    /// restored under a universal skill's name (`composerSkills`), so a
    /// default that names one is read from the workspace: a saved choice
    /// keeps resolving.
    static func skills(for template: TaskTemplate, selectedSkills: [Skill], in workspace: Workspace) -> [Skill] {
        guard !template.defaultSkillIDs.isEmpty else { return selectedSkills }
        let idSet = Set(template.defaultSkillIDs)
        let selected = selectedSkills.filter { idSet.contains($0.id.uuidString) }
        let unoffered = workspace.skills.filter { row in
            !row.isDeleted && row.isBareRestoredBuiltIn && idSet.contains(row.id.uuidString)
                && !selected.contains { $0.id == row.id }
        }
        guard !unoffered.isEmpty else { return selected }
        return (selected + unoffered).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
