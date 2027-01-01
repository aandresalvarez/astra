import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("What a task waits for")
@MainActor
struct TaskWaitingTextTests {
    private func sentence(_ reason: TaskRunStopReason?) -> String? {
        TaskWaitingText.sentence(for: .init(stopReason: reason))
    }

    // MARK: The sentence

    @Test("Each stop reason has one plain sentence", arguments: [
        (TaskRunStopReason.policyBlocked, "A policy stopped this run before it finished."),
        (.policyViolation, "A policy stopped this run before it finished."),
        (.externalOutcomePending, "The work is finished, but ASTRA has not confirmed it on GitHub."),
        (.noUsableResult, "The run ended without a usable result."),
        (.validationNotRun, "A required check did not run, so the result needs your review."),
        (.validationContractFailed, "The result did not pass its checks."),
        (.inferredValidationFailed, "The result did not pass its checks."),
        (.deliverableVerificationFailed, "The result did not pass its checks."),
        (.providerTurnEndMissing, "The provider stopped before it confirmed the end of its turn."),
        (.providerPermissionDeniedAfterApproval, "The provider refused an action that you had approved."),
        ("container_credential_refused", "ASTRA did not start the container, to protect your Google credential."),
        ("permission_delivery_uncertain", "ASTRA saved your approval, but it cannot confirm what the provider did."),
        ("permission_unresumable", "The run stopped at an action that ASTRA cannot approve safely."),
        (.capabilityRuntimeResourcesMissing, "A capability this task needs is not set up, so the run did not start."),
        (.connectorPreflightFailed, "A connection this task needs was not ready, so the run did not start."),
        ("mcp_server_executable_missing", "A tool this task needs is not installed, so the run did not start."),
        ("sandbox_unavailable", "ASTRA could not set up the macOS sandbox, so the run did not start."),
        ("read_only_input_boundary_unavailable", "ASTRA could not protect the read-only files, so the run did not start."),
        ("launch_resource_unresolved", "ASTRA could not prepare something this run needs, so it did not start."),
        ("execution_environment_unavailable", "The environment of this task is not available, so the run did not start."),
        ("host_control_transport_unavailable", "ASTRA could not set up its own tools, so the run did not start."),
        ("host_control_broker_unavailable", "ASTRA could not set up its own tools, so the run did not start."),
        ("credential_native_access_unavailable", "The provider cannot use the Git or SSH credentials this task needs."),
        ("provider_native_file_read_unavailable", "The provider cannot read a file this task needs."),
        ("repository_instruction_policy_unsupported",
         "Copilot needs an update, or another instruction setting, to run this task."),
        (.dockerDaemonUnavailable, "Docker is not running or not installed, so the run did not start."),
        (.dockerImageUnavailable, "The container image of this task is not available, so the run did not start."),
        (.dockerContextUnapproved, "Docker is set to use another computer, so the run did not start."),
        (.dockerMountFailed, "Docker could not open the folders of this task, so the run did not start."),
        (.dockerLaunchFailed, "Docker could not start the container of this task."),
        (.dockerProviderExecutableMissing, "The container image does not have what this task needs to run."),
        (.workspaceNotFound, "The folder of this workspace was not found, so the run did not start.")
    ])
    func reasons(reason: TaskRunStopReason, text: String) {
        #expect(sentence(reason) == text)
    }

    @Test("A reason that says nothing certain gives no sentence", arguments: [
        TaskRunStopReason.completed, .failed, .permissionApprovalRequired, .timeout,
        "container_credential_question", "a_reason_of_tomorrow"
    ])
    func noSentence(reason: TaskRunStopReason) {
        #expect(sentence(reason) == nil)
        #expect(sentence(nil) == nil)
    }

    @Test("An open permission comes before the reason, in the words of its card")
    func permission() {
        let payload = Self.permissionPayload
        let evidence = TaskWaitingText.Evidence(permissionRequest: payload, stopReason: .noUsableResult)
        #expect(TaskWaitingText.sentence(for: evidence) == RuntimePermissionDecisionPresentation(payload: payload).summary)
        #expect(TaskWaitingText.sentence(for: evidence)?.contains("GitHub") == true)
    }

    @Test("A change of a page shows its question")
    func pageChange() {
        let command = AgentRuntimePolicyGuard.browserCommand(fromInput: ["command": "click", "arguments": ["--label", "Save"]])
        let request = PermissionRequest.shell(command: command, toolName: "mcp__astra_browser__browser")
        let payload = PermissionBroker.approvalPayloadString(providerID: .claudeCode, request: request, reason: "Because.", grants: [])
        #expect(TaskWaitingText.sentence(for: .init(permissionRequest: payload)) == "Click “Save” on the page?")
    }

    @Test("A blocked launch gives its own title, as a sentence")
    func launchBlock() {
        let evidence = TaskWaitingText.Evidence(stopReason: .runtimeCapabilityIncompatible, launchBlock: Self.launchBlock)
        #expect(TaskWaitingText.sentence(for: evidence) == "This provider cannot use the browser.")
    }

    @Test("A question about a credential shows only while nobody answered it")
    func credentialQuestion() {
        let evidence = TaskWaitingText.Evidence(stopReason: "container_credential_question", isCredentialQuestionOpen: true)
        #expect(TaskWaitingText.sentence(for: evidence) == ContainerCredentialQuestion.title)
    }

    @Test("A pull request that waits says so, and one that is published says nothing")
    func publication() {
        func sentence(_ publication: TaskWaitingText.Publication) -> String? {
            TaskWaitingText.sentence(for: .init(stopReason: .externalOutcomePending, publication: publication))
        }
        #expect(sentence(.pending) == "The pull request of this task needs your review before ASTRA publishes it.")
        #expect(sentence(.published) == nil)
    }

    @Test("A dismissed run says nothing")
    func dismissed() {
        #expect(TaskWaitingText.sentence(for: .init(stopReason: .noUsableResult, isDismissed: true)) == nil)
    }

    // MARK: Reading it

    @Test("Only tasks that wait are read")
    func requests() throws {
        let store = try Store()
        let waiting = store.waitingTask(.noUsableResult)
        let closed = store.waitingTask(.noUsableResult)
        closed.isDone = true
        let finished = store.waitingTask(.completed)
        finished.status = .completed
        try store.save()
        #expect(TaskWaitingTextReader.requests(for: [waiting, closed, finished]).map(\.owner) == [waiting.persistentModelID])
    }

    @Test("The last run decides, and the events of an earlier one do not count")
    func lastRun() async throws {
        let store = try Store()
        let task = store.waitingTask(.policyBlocked, startedAt: Date(timeIntervalSince1970: 1_000))
        let first = try #require(store.runs.last)
        store.insert(.structuredPayloadEvent(
            task: task, eventType: TaskEventTypes.System.runtimeLaunchBlocked, payload: Self.launchBlock, run: first
        ))
        try store.save()
        #expect(await store.texts([task]) == [task.persistentModelID: "This provider cannot use the browser."])

        store.run(of: task, .policyBlocked, startedAt: Date(timeIntervalSince1970: 2_000))
        try store.save()
        #expect(await store.texts([task]) == [task.persistentModelID: "A policy stopped this run before it finished."])
    }

    @Test("The texts come from the saved history of each task")
    func histories() async throws {
        let store = try Store()
        let permission = store.waitingTask(.permissionApprovalRequired)
        TaskRuntimePermissionOpenRequestStore.recordOpenRequest(payload: Self.permissionPayload, task: permission)

        let question = store.waitingTask("container_credential_question")
        store.insert(.structuredPayloadEvent(
            task: question, eventType: ContainerCredentialTrustEvent.eventType,
            payload: ContainerCredentialTrustEvent(kind: .asked, subject: Self.subject), run: store.runs.last
        ))

        let answered = store.waitingTask("container_credential_question")
        for kind in [ContainerCredentialTrustEvent.Kind.asked, .notNow] {
            store.insert(.structuredPayloadEvent(
                task: answered, eventType: ContainerCredentialTrustEvent.eventType,
                payload: ContainerCredentialTrustEvent(kind: kind, subject: Self.subject), run: store.runs.last
            ))
        }

        let publication = store.waitingTask(.externalOutcomePending)
        store.insert(TaskEvent(
            task: publication, type: TaskExternalOutcomeEventTypes.publicationRequested, run: store.runs.last
        ))

        let dismissed = store.waitingTask(.noUsableResult)
        store.insert(TaskEvent(task: dismissed, eventType: TaskEventTypes.Task.dismissed, run: store.runs.last))
        try store.save()

        let texts = await store.texts([permission, question, answered, publication, dismissed])
        #expect(texts == [
            permission.persistentModelID: RuntimePermissionDecisionPresentation(payload: Self.permissionPayload).summary,
            question.persistentModelID: ContainerCredentialQuestion.title,
            publication.persistentModelID: "The pull request of this task needs your review before ASTRA publishes it."
        ])
    }

    @Test("A task that no longer waits loses its text")
    func leaves() async throws {
        let store = try Store()
        let task = store.waitingTask(.noUsableResult)
        let other = store.waitingTask(.validationNotRun)
        try store.save()
        let model = TaskWaitingTexts(attempts: 1)
        await model.refresh(for: [task, other], in: store.context)
        #expect(model.texts.count == 2)

        task.status = .completed
        await model.refresh(for: [task, other], in: store.context)
        #expect(Array(model.texts.keys) == [other.persistentModelID])
    }

    @Test("A change that is not saved gives no text until it is")
    func unsaved() async throws {
        let store = try Store()
        let task = store.waitingTask(.noUsableResult)
        try store.save()
        let model = TaskWaitingTexts(attempts: 1)
        await model.refresh(for: [task], in: store.context)
        #expect(model.texts.count == 1)

        task.updatedAt = Date(timeIntervalSince1970: 5_000)
        await model.refresh(for: [task], in: store.context)
        #expect(model.texts.isEmpty)
        try store.save()
        await model.refresh(for: [task], in: store.context)
        #expect(model.texts.count == 1)
    }

    // MARK: Fixtures

    private static let launchBlock = TaskRunLaunchBlockPayload(
        kind: .runtimeIncompatible, title: "This provider cannot use the browser", message: "Choose another provider."
    )
    private static let subject = ContainerCredentialSubject(
        credentialID: "google", project: "/tmp/sample/.git", projectName: "sample", source: "build"
    )
    private static let permissionPayload = PermissionBroker.approvalPayloadString(
        providerID: .claudeCode,
        request: .shell(command: "gh pr list", toolName: "Bash"),
        reason: "The command needs the network.",
        grants: [.shellCommand(executable: "gh", pattern: "gh pr list")],
        requestID: "sample-request"
    )

    @MainActor
    private final class Store {
        let container: ModelContainer
        private(set) var runs: [TaskRun] = []
        var context: ModelContext { container.mainContext }

        init() throws {
            container = try ModelContainer(
                for: ASTRASchema.current,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            context.autosaveEnabled = false
        }

        func waitingTask(
            _ reason: TaskRunStopReason, startedAt: Date = Date(timeIntervalSince1970: 1_000)
        ) -> AgentTask {
            let task = AgentTask(title: "Sample", goal: "goal")
            context.insert(task)
            task.status = .pendingUser
            // Not "missing": that is a task from before open requests were stored.
            task.runtimePermissionOpenRequestsJSON = "[]"
            run(of: task, reason, startedAt: startedAt)
            return task
        }

        func run(of task: AgentTask, _ reason: TaskRunStopReason, startedAt: Date) {
            let run = TaskRun(task: task)
            context.insert(run)
            run.startedAt = startedAt
            run.status = .completed
            run.typedStopReason = reason
            runs.append(run)
        }

        func insert(_ event: TaskEvent) { context.insert(event) }
        func save() throws { try context.save() }

        func texts(_ tasks: [AgentTask]) async -> [PersistentIdentifier: String] {
            let model = TaskWaitingTexts(attempts: 1)
            await model.refresh(for: tasks, in: context)
            return model.texts
        }
    }
}
