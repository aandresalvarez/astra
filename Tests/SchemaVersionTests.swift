import Foundation
import CoreData
import SQLite3
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore

@Suite("Schema Versioning")
struct SchemaVersionTests {
    @Test("SchemaV1 declares all 10 model types")
    func v1ModelCount() {
        #expect(ASTRASchemaV1.models.count == 10)
    }

    @Test("SchemaV2 declares all 10 model types")
    func v2ModelCount() {
        #expect(ASTRASchemaV2.models.count == 10)
    }

    @Test("SchemaV3 declares all 10 model types")
    func v3ModelCount() {
        #expect(ASTRASchemaV3.models.count == 10)
    }

    @Test("SchemaV4 declares all 10 model types")
    func v4ModelCount() {
        #expect(ASTRASchemaV4.models.count == 10)
    }

    @Test("SchemaV5 declares all 10 model types")
    func v5ModelCount() {
        #expect(ASTRASchemaV5.models.count == 10)
    }

    @Test("SchemaV6 declares all 10 model types")
    func v6ModelCount() {
        #expect(ASTRASchemaV6.models.count == 10)
    }

    @Test("SchemaV7 declares all 10 model types")
    func v7ModelCount() {
        #expect(ASTRASchemaV7.models.count == 10)
    }

    @Test("Historical V7 and V8 schemas keep frozen core model identities")
    func historicalV7AndV8SchemasKeepFrozenCoreModelIdentities() {
        #expect(ASTRASchemaV7.models.contains { $0 == ASTRASchemaV7.Workspace.self })
        #expect(ASTRASchemaV7.models.contains { $0 == ASTRASchemaV7.AgentTask.self })
        #expect(!ASTRASchemaV7.models.contains { $0 == Workspace.self })
        #expect(!ASTRASchemaV7.models.contains { $0 == AgentTask.self })
        #expect(ASTRASchemaV8.models.contains { $0 == ASTRASchemaV8.Workspace.self })
        #expect(ASTRASchemaV8.models.contains { $0 == ASTRASchemaV8.AgentTask.self })
        #expect(!ASTRASchemaV8.models.contains { $0 == Workspace.self })
        #expect(!ASTRASchemaV8.models.contains { $0 == AgentTask.self })
        #expect(ASTRASchemaV8.models.contains { $0 == ASTRASchemaV8.WorkspaceApp.self })
        #expect(!ASTRASchemaV8.models.contains { $0 == WorkspaceApp.self })
    }

    @Test("SchemaV1 version identifier is 1.0.0")
    func v1VersionIdentifier() {
        #expect(ASTRASchemaV1.versionIdentifier == Schema.Version(1, 0, 0))
    }

    @Test("SchemaV2 version identifier is 2.0.0")
    func v2VersionIdentifier() {
        #expect(ASTRASchemaV2.versionIdentifier == Schema.Version(2, 0, 0))
    }

    @Test("SchemaV3 version identifier is 3.0.0")
    func v3VersionIdentifier() {
        #expect(ASTRASchemaV3.versionIdentifier == Schema.Version(3, 0, 0))
    }

    @Test("SchemaV4 version identifier is 4.0.0")
    func v4VersionIdentifier() {
        #expect(ASTRASchemaV4.versionIdentifier == Schema.Version(4, 0, 0))
    }

    @Test("SchemaV5 version identifier is 5.0.0")
    func v5VersionIdentifier() {
        #expect(ASTRASchemaV5.versionIdentifier == Schema.Version(5, 0, 0))
    }

    @Test("SchemaV6 version identifier is 6.0.0")
    func v6VersionIdentifier() {
        #expect(ASTRASchemaV6.versionIdentifier == Schema.Version(6, 0, 0))
    }

    @Test("SchemaV7 version identifier is 7.0.0")
    func v7VersionIdentifier() {
        #expect(ASTRASchemaV7.versionIdentifier == Schema.Version(7, 0, 0))
    }

    @Test("SchemaV8 declares 15 model types (10 + 5 Workspace App models)")
    func v8ModelCount() {
        #expect(ASTRASchemaV8.models.count == 15)
    }

    @Test("SchemaV8 version identifier is 8.0.0")
    func v8VersionIdentifier() {
        #expect(ASTRASchemaV8.versionIdentifier == Schema.Version(8, 0, 0))
    }

    @Test("SchemaV9 declares 16 model types (V8 + Google OAuth account profiles)")
    func v9ModelCount() {
        #expect(ASTRASchemaV9.models.count == 16)
        #expect(ASTRASchemaV9.models.contains { $0 == ASTRASchemaV9.GoogleOAuthAccountProfile.self })
        #expect(!ASTRASchemaV9.models.contains { $0 == GoogleOAuthAccountProfile.self })
    }

    @Test("SchemaV9 version identifier is 9.0.0")
    func v9VersionIdentifier() {
        #expect(ASTRASchemaV9.versionIdentifier == Schema.Version(9, 0, 0))
    }

    @Test("SchemaV10 declares 16 model types and keeps pack profile fields on Workspace")
    func v10ModelCountAndPackProfileFields() {
        #expect(ASTRASchemaV10.models.count == 16)
        #expect(ASTRASchemaV10.models.contains { $0 == ASTRASchemaV10.GoogleOAuthAccountProfile.self })
        #expect(!ASTRASchemaV10.models.contains { $0 == AgentTask.self })
    }

    @Test("SchemaV10 version identifier is 10.0.0")
    func v10VersionIdentifier() {
        #expect(ASTRASchemaV10.versionIdentifier == Schema.Version(10, 0, 0))
    }

    @Test("SchemaV11 declares 16 model types and keeps typed runtime state fields")
    func v11ModelCountAndTypedRuntimeStateFields() {
        #expect(ASTRASchemaV11.models.count == 16)
        #expect(ASTRASchemaV11.models.contains { $0 == ASTRASchemaV11.AgentTask.self })
        #expect(ASTRASchemaV11.models.contains { $0 == ASTRASchemaV11.TaskRun.self })
        #expect(!ASTRASchemaV11.models.contains { $0 == AgentTask.self })
        #expect(!ASTRASchemaV11.models.contains { $0 == TaskRun.self })

        let task = ASTRASchemaV11.AgentTask()
        #expect(task.runtimePermissionOpenRequestsJSON == "[]")
        #expect(task.runtimePermissionGrantsJSON == "[]")

        let run = ASTRASchemaV11.TaskRun()
        #expect(run.providerLaunchSignatureJSON == nil)
    }

    @Test("SchemaV11 version identifier is 11.0.0")
    func v11VersionIdentifier() {
        #expect(ASTRASchemaV11.versionIdentifier == Schema.Version(11, 0, 0))
    }

    @Test("Runtime-only V12 freezes the orphaned 16-entity shape")
    func runtimeOnlyV12IsFrozen() {
        #expect(ASTRASchemaV12RuntimeOnly.models.count == 16)
        #expect(ASTRASchemaV12RuntimeOnly.models.contains { $0 == ASTRASchemaV12RuntimeOnly.AgentTask.self })
        #expect(!ASTRASchemaV12RuntimeOnly.models.contains { $0 == AgentTask.self })
        #expect(!ASTRASchemaV12RuntimeOnly.models.contains { $0 == FeedbackReport.self })

        let task = ASTRASchemaV12RuntimeOnly.AgentTask()
        #expect(task.runtimeExplicitlySelected == false)
    }

    @Test("Production V12 freezes the 17-entity feedback shape")
    func productionV12IsFrozen() {
        #expect(ASTRASchemaV12.models.count == 17)
        #expect(ASTRASchemaV12.models.contains { $0 == ASTRASchemaV12RuntimeOnly.AgentTask.self })
        #expect(ASTRASchemaV12.models.contains { $0 == ASTRASchemaV12Models.FeedbackReport.self })
        #expect(!ASTRASchemaV12.models.contains { $0 == AgentTask.self })
        #expect(!ASTRASchemaV12.models.contains { $0 == FeedbackReport.self })
    }

    @Test("Feedback-only V12 freezes the historical V11 task shape plus feedback")
    func feedbackOnlyV12IsFrozen() {
        #expect(ASTRASchemaV12FeedbackOnly.models.count == 17)
        #expect(ASTRASchemaV12FeedbackOnly.models.contains { $0 == ASTRASchemaV11.AgentTask.self })
        #expect(ASTRASchemaV12FeedbackOnly.models.contains { $0 == ASTRASchemaV12Models.FeedbackReport.self })
        #expect(!ASTRASchemaV12FeedbackOnly.models.contains { $0 == ASTRASchemaV12RuntimeOnly.AgentTask.self })
        #expect(!ASTRASchemaV12FeedbackOnly.models.contains { $0 == AgentTask.self })
    }

    @Test("SchemaV13 freezes the reconciled production task graph")
    func v13IsFrozen() {
        #expect(ASTRASchemaV13.models.count == 18)
        #expect(ASTRASchemaV13.models.contains { $0 == ASTRASchemaV12RuntimeOnly.AgentTask.self })
        #expect(ASTRASchemaV13.models.contains { $0 == ASTRASchemaV12Models.FeedbackReport.self })
        #expect(ASTRASchemaV13.models.contains { $0 == ASTRASchemaV13Models.PersistentStoreMigrationRecord.self })
        #expect(!ASTRASchemaV13.models.contains { $0 == AgentTask.self })
    }

    @MainActor
    @Test("SchemaV14 declares current models and task-owned canvas preference")
    func v14ModelCountAndCanvasPreferenceField() throws {
        #expect(ASTRASchemaV14.models.count == 18)
        #expect(ASTRASchemaV14.models.contains { $0 == ASTRASchemaV14Models.AgentTask.self })
        #expect(!ASTRASchemaV14.models.contains { $0 == AgentTask.self })
        // Entities with no relationship edge into the frozen closure stay live,
        // so their declared V14 shape is still the current declaration.
        #expect(ASTRASchemaV14.models.contains { $0 == FeedbackReport.self })
        #expect(ASTRASchemaV14.models.contains { $0 == PersistentStoreMigrationRecord.self })

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [config]
        )
        let context = container.mainContext
        let task = AgentTask(title: "Typed State", goal: "Verify typed state")
        context.insert(task)
        let run = TaskRun(task: task)
        context.insert(run)
        try context.save()

        #expect(task.runtimeExplicitlySelected == false)
        #expect(task.runtimePermissionOpenRequestsJSON == "[]")
        #expect(task.runtimePermissionGrantsJSON == "[]")
        #expect(task.rememberedWorkspaceCanvasItemRawValue == nil)
        #expect(run.providerLaunchSignatureJSON == nil)
    }

    @MainActor
    @Test("SchemaV15 adds durable task turn requests")
    func v15ModelCountAndTurnRequestField() throws {
        #expect(ASTRASchemaV15.models.count == 19)
        #expect(ASTRASchemaV15.models.contains { $0 == ASTRASchemaV15Models.TaskTurnRequest.self })
        #expect(!ASTRASchemaV15.models.contains { $0 == TaskTurnRequest.self })

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [config]
        )
        let context = container.mainContext
        let task = AgentTask(title: "Durable turn", goal: "Persist user intent")
        context.insert(task)
        let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1)
        context.insert(request)
        try context.save()

        #expect(try TaskTurnRequestRepository.requests(for: task, in: context).map(\.id) == [request.id])
        #expect(request.state == .waitingForWorker)
    }

    @MainActor
    @Test("SchemaV16 persists every execution request kind with immutable launch inputs")
    func v16UniversalExecutionRequestContract() throws {
        #expect(ASTRASchemaV16.models.count == 19)
        #expect(ASTRASchemaV16.models.contains { $0 == TaskTurnRequest.self })

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [config]
        )
        let context = container.mainContext
        let task = AgentTask(
            title: "Universal request",
            goal: "Preserve execution intent",
            tokenBudget: 12_345,
            model: "test-model",
            runtime: .codexCLI
        )
        task.runtimeExplicitlySelected = true
        task.maxTurns = 9
        task.useAgentTeam = true
        task.teamSize = 4
        task.teamInstructions = "Coordinate deterministically."
        context.insert(task)

        let claim = TaskExecutionResourceClaim(
            kind: .workspace,
            key: "/tmp/universal-request",
            access: .shared
        )
        for (index, kind) in TaskExecutionRequestKind.allCases.enumerated() {
            context.insert(TaskTurnRequest(
                task: task,
                messageEventID: UUID(),
                sequence: index + 1,
                kind: kind,
                resourceClaims: [claim]
            ))
        }
        try context.save()

        let requests = try TaskTurnRequestRepository.requests(for: task, in: context)
        #expect(requests.map(\.kind) == TaskExecutionRequestKind.allCases)
        #expect(requests.allSatisfy { $0.sourceEventID == $0.messageEventID })
        #expect(requests.allSatisfy { $0.runtimeIDSnapshot == AgentRuntimeID.codexCLI.rawValue })
        #expect(requests.allSatisfy { $0.modelSnapshot == "test-model" })
        #expect(requests.allSatisfy { $0.tokenBudgetSnapshot == 12_345 })
        #expect(requests.allSatisfy { $0.executionPolicySnapshot?.maxTurns == 9 })
        #expect(requests.allSatisfy { $0.executionPolicySnapshot?.teamSize == 4 })
        #expect(requests.allSatisfy { $0.resourceClaims == [claim] })
    }

    @Test("SchemaV12 version identifier is 12.0.0")
    func v12VersionIdentifier() {
        #expect(ASTRASchemaV12.versionIdentifier == Schema.Version(12, 0, 0))
    }

    @Test("SchemaV13 version identifier is 13.0.0")
    func v13VersionIdentifier() {
        #expect(ASTRASchemaV13.versionIdentifier == Schema.Version(13, 0, 0))
    }

    @Test("SchemaV14 version identifier is 14.0.0")
    func v14VersionIdentifier() {
        #expect(ASTRASchemaV14.versionIdentifier == Schema.Version(14, 0, 0))
    }

    @Test("SchemaV15 version identifier is 15.0.0")
    func v15VersionIdentifier() {
        #expect(ASTRASchemaV15.versionIdentifier == Schema.Version(15, 0, 0))
    }

    @Test("SchemaV16 version identifier is 16.0.0")
    func v16VersionIdentifier() {
        #expect(ASTRASchemaV16.versionIdentifier == Schema.Version(16, 0, 0))
    }

    @Test("SchemaV17 version identifier is 17.0.0")
    func v17VersionIdentifier() {
        #expect(ASTRASchemaV17.versionIdentifier == Schema.Version(17, 0, 0))
        #expect(ASTRASchemaV17.models.count == 19)
        // V17 was briefly the first schema to declare the live graph again (for
        // TaskRun.hasProtocolEvents), but V18 repoints it at the frozen
        // ASTRASchemaV17Models copies so AgentTask.reasoningEffort could not
        // move its fingerprint. TaskTurnRequest never joined this relationship
        // closure, so it stays live across the freeze.
        #expect(!ASTRASchemaV17.models.contains { $0 == TaskRun.self })
        #expect(!ASTRASchemaV17.models.contains { $0 == AgentTask.self })
        #expect(ASTRASchemaV17.models.contains { $0 == TaskTurnRequest.self })
        #expect(!ASTRASchemaV16.models.contains { $0 == TaskRun.self })
    }

    @Test("SchemaV18 version identifier is 18.0.0")
    func v18VersionIdentifier() {
        #expect(ASTRASchemaV18.versionIdentifier == Schema.Version(18, 0, 0))
        #expect(ASTRASchemaV18.models.count == 19)
        #expect(ASTRASchemaV18.models.contains { $0 == ASTRASchemaV18Models.AgentTask.self })
        #expect(ASTRASchemaV18.models.contains { $0 == ASTRASchemaV18Models.TaskSchedule.self })
        #expect(!ASTRASchemaV18.models.contains { $0 == AgentTask.self })
        #expect(!ASTRASchemaV18.models.contains { $0 == TaskSchedule.self })
        #expect(ASTRASchemaV18.models.contains { $0 == TaskTurnRequest.self })

        let task = ASTRASchemaV18Models.AgentTask()
        #expect(task.reasoningEffort == nil)
    }

    @Test("SchemaV19 version identifier is 19.0.0")
    func v19VersionIdentifier() {
        #expect(ASTRASchemaV19.versionIdentifier == Schema.Version(19, 0, 0))
        #expect(ASTRASchemaV19.models.count == 19)
        #expect(ASTRASchemaV19.models.contains { $0 == ASTRASchemaV19Models.TaskSchedule.self })
        #expect(ASTRASchemaV19.models.contains { $0 == ASTRASchemaV19Models.Connector.self })
        #expect(!ASTRASchemaV19.models.contains { $0 == Connector.self })
        #expect(!ASTRASchemaV19.models.contains { $0 == Workspace.self })

        let schedule = ASTRASchemaV19Models.TaskSchedule()
        #expect(schedule.reasoningEffort == nil)
    }

    @Test("SchemaV20 version identifier is 20.0.0")
    func v20VersionIdentifier() {
        #expect(ASTRASchemaV20.versionIdentifier == Schema.Version(20, 0, 0))
        #expect(ASTRASchemaV20.models.count == 19)
        #expect(ASTRASchemaV20.models.contains { $0 == ASTRASchemaV20Models.Connector.self })
        #expect(ASTRASchemaV20.models.contains { $0 == ASTRASchemaV20Models.Workspace.self })
    }

    @Test("Plugins 2.0 uses a new V21 schema after original V20")
    func v21VersionIdentifier() {
        #expect(ASTRASchemaV21.versionIdentifier == Schema.Version(21, 0, 0))
        #expect(ASTRASchemaV21.models.count == 22)
        #expect(ASTRASchemaV21.models.contains { $0 == ASTRASchemaV21Models.PluginActivation.self })
        #expect(ASTRASchemaV21.models.contains { $0 == ASTRASchemaV21Models.AccountBinding.self })
        #expect(ASTRASchemaV21.models.contains { $0 == PluginOperationReceipt.self })
        #expect(ASTRASchemaV21.models.contains { $0 == ASTRASchemaV21Models.AgentTask.self })
        #expect(!ASTRASchemaV21.models.contains { $0 == AgentTask.self })
        #expect(!ASTRASchemaV21.models.contains { $0 == TaskEvent.self })
    }

    @Test("V22 is frozen, without a task's events list")
    func v22VersionIdentifier() {
        #expect(ASTRASchemaV22.versionIdentifier == Schema.Version(22, 0, 0))
        #expect(ASTRASchemaV22.models.count == 22)
        #expect(ASTRASchemaV22.models.contains { $0 == ASTRASchemaV22Models.AgentTask.self })
        #expect(!ASTRASchemaV22.models.contains { $0 == Workspace.self })
        #expect(!ASTRASchemaV22.models.contains { $0 == AgentTask.self })
        #expect(!ASTRASchemaV22.models.contains { $0 == TaskEvent.self })
        let task = Schema(versionedSchema: ASTRASchemaV22.self).entitiesByName["AgentTask"]
        #expect(task?.relationshipsByName["events"] == nil)
        #expect(task?.relationshipsByName["runs"] != nil)
        let frozen = Schema(versionedSchema: ASTRASchemaV21.self).entitiesByName["AgentTask"]
        #expect(frozen?.relationshipsByName["events"] != nil)
    }

    @Test("V23 lists the live models, and adds only what an archived workspace keeps")
    func v23VersionIdentifier() {
        #expect(ASTRASchemaV23.versionIdentifier == Schema.Version(23, 0, 0))
        #expect(ASTRASchemaV23.models.count == 22)
        #expect(ASTRASchemaV23.models.contains { $0 == Workspace.self })
        #expect(ASTRASchemaV23.models.contains { $0 == AgentTask.self })
        let before = Schema(versionedSchema: ASTRASchemaV22.self).entitiesByName
        let after = Schema(versionedSchema: ASTRASchemaV23.self).entitiesByName
        #expect(Set(before.keys) == Set(after.keys))
        for (name, entity) in after {
            let added = Set(entity.attributesByName.keys).subtracting(before[name]?.attributesByName.keys.map { $0 } ?? [])
            #expect(added == (name == "Workspace" ? ["archivedAt", "tileLetters", "tileColorName"] : []), "\(name)")
            #expect(entity.attributesByName.count == (before[name]?.attributesByName.count ?? 0) + added.count, "\(name)")
            #expect(Set(entity.relationshipsByName.keys) == Set(before[name]?.relationshipsByName.keys.map { $0 } ?? []), "\(name)")
            #expect(added.allSatisfy { entity.attributesByName[$0]?.isOptional == true })
        }
    }

    @Test("Advertised current schema matches the compiled current model")
    func advertisedCurrentSchemaMatchesCompiledModel() {
        #expect(ASTRASchema.currentVersion == 23)
        #expect(ASTRASchemaV23.versionIdentifier == Schema.Version(ASTRASchema.currentVersion, 0, 0))
    }

    @Test("Migration plan lists SchemaV1 through SchemaV23")
    func migrationPlanHasVersions() {
        #expect(ASTRAMigrationPlan.schemas.count == 23)
    }

    @Test("Migration plan has V1 to V23 lightweight stages")
    func migrationPlanHasStage() {
        #expect(ASTRAMigrationPlan.stages.count == 22)
    }

    @Test("Orphan recovery plan keeps the colliding V12 isolated")
    func orphanRecoveryPlanIsIsolated() {
        // The isolated V12 recovery plans migrate their colliding-V12 store
        // forward to current: V12x → V13 → … → V19 → V20.
        #expect(ASTRAOrphanedV12MigrationPlan.schemas.count == 12)
        #expect(ASTRAOrphanedV12MigrationPlan.stages.count == 11)
        #expect(ASTRAFeedbackOnlyV12MigrationPlan.schemas.count == 12)
        #expect(ASTRAFeedbackOnlyV12MigrationPlan.stages.count == 11)
    }

    @Test("Frozen V12 and V13 schemas match all observed on-disk fingerprints")
    func frozenV12FingerprintsMatchObservedStores() throws {
        #expect(try modelDigest(for: ASTRASchemaV12RuntimeOnly.self) == "gOyhETqn0JsdoYEzwTW4HL0JczNjjAZAP1RnTqyP2OVdSMByOnWSLe1yi6MGcwuSHctPUYlM7dhh3FoKv2Xrug==")
        #expect(try modelDigest(for: ASTRASchemaV12FeedbackOnly.self) == "MMAHCJmoTDsXR0SV6RF+goUZ2DBiNuwEtnq3KS3v0jcU8kGeSbQeZrrAeIFkfK4/xgALX2J2CrYJYdsoc9P0sg==")
        #expect(try modelDigest(for: ASTRASchemaV12.self) == "8A20+TTf27Ld2ivltxATZ9CEzlihL4bWotqJTiVHIMS+OB7pT8DKDKjw48YapWPv4ZpglJnfTLrpPJ8XZD4bkw==")
        #expect(try modelDigest(for: ASTRASchemaV13.self) == "F8EAtnO6XEb1sTTzkmpQUCUI4Rhv0yDneoWeElmC/fO2XA9uaRoyDqz1e68zWR6m3tZQ/tFZp3p+95HDlzt+4g==")
    }

    @Test("Canonical V15 schema fingerprint stays frozen")
    func frozenV15FingerprintMatchesCanonicalStore() throws {
        let digest = try modelDigest(for: ASTRASchemaV15.self)
        #expect(
            digest == "JHH5ue6NwPzbFrSTCEmxo8VfUAVJouJt4yYYetH6viYRqY/DdG8CNMdMGaRv6e0bMuvTflo4EaLVxwwbgix/Lg==",
            "Actual canonical V15 digest: \(digest)"
        )
        // The canonical durable-turn V15 store uses this checksum. The
        // incompatible external-operation branch reused 15.0.0 with checksum
        // fjNnIAoVBrprvCS0R9NHWeJKEu/l0I7XjMZHs9trXEk=; pinning the canonical
        // value prevents another same-version model collision.
        #expect(
            try modelChecksum(for: ASTRASchemaV15.self) == "20EX/Ki6+0dMVN122sYI+u0kxAw7mMDBSRVharTGbbQ="
        )
    }

    @Test("Canonical production V18 schema fingerprint stays frozen")
    func frozenV18FingerprintMatchesProductionStore() throws {
        let digest = try modelDigest(for: ASTRASchemaV18.self)
        #expect(
            digest == "sX7YIEEa2gaaqMFs2u087mk4QCBzx7qVz/aReOsjjH6XMateKJelKNQNbBUOT8vlBnbOt7/q9id6j9u8Xk3vrA==",
            "Actual production V18 digest: \(digest)"
        )
        #expect(
            try modelChecksum(for: ASTRASchemaV18.self) == "GyxI4Mt88IZb3oSQzDlsN5yStisWwD7N71RbIVwvGtg="
        )
    }

    @Test("Production V19 schema fingerprint stays frozen")
    func frozenV19FingerprintMatchesProductionStore() throws {
        // Captured from V19 while it still listed the live models, and checked
        // against a real V19 store's NSStoreModelVersionHashesDigest. V20 freezes
        // V19 into ASTRASchemaV19Models; if this moves, that hand-copied graph
        // drifted - fix the frozen class, never the pin.
        let digest = try modelDigest(for: ASTRASchemaV19.self)
        #expect(
            digest == "1Svltuscsgk7AHl11SFZkC3ubuQ4QsEam2xzFEVqtoykJoT/x92NzSEfIP3CU6jvQYiQE6cJnm0/L4Dc2dh/dA==",
            "Actual production V19 digest: \(digest)"
        )
        let checksum = try modelChecksum(for: ASTRASchemaV19.self)
        #expect(checksum == "duKdx2u5oRtENSXcuKBC5TLK6WuuZ6XvGNTbXu/ICPI=", "Actual production V19 checksum: \(checksum)")
    }

    @Test("Production V21 schema fingerprint stays frozen")
    func frozenV21FingerprintMatchesProductionStore() throws {
        // Read from the production store's own metadata on 2026-12-01, while
        // V21 still listed the live models. V22 freezes V21 into
        // ASTRASchemaV21Models; if this moves, that copy drifted from what is
        // on disk - fix the frozen class, never the pin.
        let digest = try modelDigest(for: ASTRASchemaV21.self)
        #expect(
            digest == "x4HJ9vLbCE5CFVqLVXIuQ0OLazR1tqN9pHAdomJihKA86YkmWmW4xRnLcmg1bqYL+KnuO37gaEb1rCYiWvr7GQ==",
            "Actual production V21 digest: \(digest)"
        )
        let checksum = try modelChecksum(for: ASTRASchemaV21.self)
        #expect(checksum == "5PObKQVApyScK208aNmlwbEPA1bQbTczEg3JSz0JkT4=", "Actual production V21 checksum: \(checksum)")
    }

    @Test("Production V22 schema fingerprint stays frozen")
    func frozenV22FingerprintMatchesExistingStore() throws {
        // Read from the metadata of an existing V22 store, written while V22
        // still listed the live models. V23 freezes V22 into
        // ASTRASchemaV22Models; if this moves, that copy drifted from what is
        // on disk - fix the frozen class, never the pin.
        let digest = try modelDigest(for: ASTRASchemaV22.self)
        #expect(
            digest == "MbuJrVRjCj15+kS+p0hL8LNyjS2Fc9nGvw3XRGL0MnqoZMnZXkaDoWJTIF7ZTOJScP7y6cxlVI308Om9eWi8Ww==",
            "Actual V22 digest: \(digest)"
        )
        let checksum = try modelChecksum(for: ASTRASchemaV22.self)
        #expect(checksum == "+IyCldXrX6E4rd6cb5sMs6/j7kU0pU3qcA4lcHFp0MA=", "Actual V22 checksum: \(checksum)")
    }

    @Test("A V22 store opens with every workspace in use and no letters or color chosen")
    func v22StoreOpensWithWorkspacesInUse() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-v22-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        do {
            let container = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV22.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = ModelContext(container)
            let workspace = ASTRASchemaV22Models.Workspace()
            workspace.name = "Existing V22"
            workspace.isStarred = true
            context.insert(workspace)
            let task = ASTRASchemaV22Models.AgentTask()
            task.title = "Kept"
            task.workspace = workspace
            context.insert(task)
            try context.save()
        }
        for pass in 0..<2 {
            let container = try ModelContainer(
                for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = ModelContext(container)
            let workspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
            #expect(workspace.name == "Existing V22")
            #expect(workspace.isStarred)
            #expect(workspace.tasks.map(\.title) == ["Kept"])
            #expect(workspace.isArchived == (pass == 1))
            #expect(workspace.tileLetters == (pass == 1 ? "EX" : nil))
            #expect(workspace.tileColorName == (pass == 1 ? "green" : nil))
            workspace.archivedAt = Date()
            workspace.tileLetters = "EX"
            workspace.tileColorName = "green"
            try context.save()
        }
    }

    @Test("A V21 store keeps its history when a task stops listing its events")
    func v21StoreKeepsHistoryWithoutTheEventsList() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-v21-events-list-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let taskID: UUID
        let otherTaskID: UUID
        let runID: UUID

        do {
            // The shape production wrote: the task lists its events.
            let container = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV21.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = ModelContext(container)
            let workspace = ASTRASchemaV21Models.Workspace()
            workspace.name = "Existing V21"
            workspace.primaryPath = "/tmp/existing-v21"
            context.insert(workspace)
            let task = ASTRASchemaV21Models.AgentTask()
            task.title = "Long chat"
            task.workspace = workspace
            context.insert(task)
            let other = ASTRASchemaV21Models.AgentTask()
            other.title = "Other chat"
            other.workspace = workspace
            context.insert(other)
            let run = ASTRASchemaV21Models.TaskRun()
            run.task = task
            context.insert(run)
            var listed: [ASTRASchemaV21Models.TaskEvent] = []
            for index in 0..<40 {
                let event = ASTRASchemaV21Models.TaskEvent()
                event.type = index % 2 == 0 ? "user.message" : "agent.response"
                event.payload = "message \(index)"
                event.run = run
                context.insert(event)
                listed.append(event)
            }
            task.events = listed
            let stray = ASTRASchemaV21Models.TaskEvent()
            stray.type = "user.message"
            stray.payload = "other task"
            context.insert(stray)
            other.events = [stray]
            try context.save()
            taskID = task.id
            otherTaskID = other.id
            runID = run.id
        }
        let indexesBefore = try Self.eventIndexes(at: storeURL)
        #expect(indexesBefore.contains { $0.contains("ZTASK") })

        do {
            let container = try ModelContainer(
                for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let tasks = try context.fetch(FetchDescriptor<AgentTask>())
            let task = try #require(tasks.first { $0.id == taskID })
            let other = try #require(tasks.first { $0.id == otherTaskID })
            #expect(task.events.count == 40)
            #expect(Set(task.events.map(\.payload)) == Set((0..<40).map { "message \($0)" }))
            #expect(task.events.allSatisfy { $0.run?.id == runID && $0.task?.id == taskID })
            #expect(TaskHistoryRead.events(for: task, ofTypes: ["user.message"]).count == 20)
            #expect(other.events.map(\.payload) == ["other task"])

            // New history lands beside the old, and a deletion still takes
            // all of it.
            context.insert(TaskEvent(task: task, type: "user.message", payload: "after the migration"))
            try context.save()
            #expect(task.events.count == 41)
            context.delete(task)
            try context.save()
            #expect(try context.fetch(FetchDescriptor<TaskEvent>()).map(\.payload) == ["other task"])
        }
        // Same column, same index: reads by owner stay indexed.
        #expect(try Self.eventIndexes(at: storeURL) == indexesBefore)
    }

    private static func eventIndexes(at storeURL: URL) throws -> [String] {
        var database: OpaquePointer?
        // Read-write: a read-only connection cannot open a write-ahead-log
        // store whose shared-memory file the container has just removed.
        guard sqlite3_open_v2(storeURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5_000)
        var statement: OpaquePointer?
        let sql = "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'ZTASKEVENT' ORDER BY name"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            Issue.record("sqlite: \(String(cString: sqlite3_errmsg(database)))")
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { sqlite3_finalize(statement) }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) { names.append(String(cString: text)) }
        }
        return names
    }

    @Test("V20 matches the original account-fields Dev store, not another V20 shape")
    func v20FingerprintMatchesExistingDevStore() throws {
        // Read from an existing store written by 9c2e330b0175, before the
        // Plugins branch reused 20.0.0 for PluginActivation/AccountBinding.
        // Pin the observed shape so changing the live graph requires a new
        // version instead of silently breaking these already-written stores.
        #expect(try modelDigest(for: ASTRASchemaV20.self)
            == "6cQiw2kBfDBspXv8xxBgAW4At3UeNNURek6kfI6rMYX3b7pzQkDnTUhCND9fdVJPVar6/Sm5/OqJmiWOsGa7Lw==")
        #expect(try modelChecksum(for: ASTRASchemaV20.self)
            == "uvXqoT2QHoqI1yo2j6ak39BCJrvsbou+4r5HwsWizNw=")
    }

    @Test("Frozen V14 and V16 schema fingerprints survive the V17 column")
    func frozenV14AndV16FingerprintsMatchPreFreezeShapes() throws {
        // Captured from V14/V16 while they still listed the live models, before
        // TaskRun gained hasProtocolEvents. If either moves, the hand-copied
        // ASTRASchemaV14Models graph drifted - fix the frozen class, never the
        // pin, or on-disk 14.0.0/16.0.0 stores stop matching their declared
        // shape in the field.
        let digest14 = try modelDigest(for: ASTRASchemaV14.self)
        #expect(
            digest14 == "DipBbLERxzq7N7/prACgIVPl5Dwng1XSiQRUqtVDldPem/oMEp3K9DfxhFQBvONUFIvMto80If+TRURR/2eCzg==",
            "Actual V14 digest: \(digest14)"
        )
        #expect(
            try modelChecksum(for: ASTRASchemaV14.self) == "rqjUM9hBjypKSNEXYPGAapCbd8adats4QJxGB60IDYk="
        )
        let digest16 = try modelDigest(for: ASTRASchemaV16.self)
        #expect(
            digest16 == "ZUDsekDTZWgClMcrVd8q7gdm3qtYmyoOv4EGJtEUO0IyH3mEm1XtiO0RMcxnJqFDj06rZ/DR2vVhmbkorbvU9g==",
            "Actual V16 digest: \(digest16)"
        )
        #expect(
            try modelChecksum(for: ASTRASchemaV16.self) == "WokCppeQMvPUAheqVXpl7pRrLryBleLBCZOLFO+gHdc="
        )
    }

    @Test("ModelContainer can be created with versioned schema")
    func containerCreation() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [config]
        )
        #expect(container.schema.entities.count == 22)
    }

    @MainActor
    @Test("Versioned container supports full CRUD cycle")
    func crudCycle() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [config]
        )
        let context = container.mainContext

        let workspace = Workspace(name: "Test", primaryPath: "/tmp/schema-test")
        context.insert(workspace)
        #expect(workspace.enabledGlobalToolIDs.isEmpty)
        #expect(workspace.enabledCapabilityIDs.isEmpty)
        #expect(workspace.isStarred == false)
        #expect(workspace.activeWorkingPath == nil)
        #expect(workspace.activeExecutionEnvironmentJSON == nil)

        let skill = Skill(name: "Reader", allowedTools: ["Read"])
        skill.workspace = workspace
        context.insert(skill)

        let connector = Connector(name: "API", serviceType: "rest_api")
        connector.workspace = workspace
        context.insert(connector)

        let tool = LocalTool(name: "Build", command: "swift build")
        tool.workspace = workspace
        context.insert(tool)

        #expect(skill.originPackageID == nil)
        #expect(connector.originPackageID == nil)
        #expect(tool.originPackageID == nil)

        let task = AgentTask(title: "Test Task", goal: "Do something", workspace: workspace)
        task.skills = [skill]
        #expect(task.executionRootPath == nil)
        #expect(ExecutionEnvironmentStore.decode(task.executionEnvironmentSnapshotJSON).isHost)
        context.insert(task)

        let run = TaskRun(task: task)
        #expect(ExecutionEnvironmentStore.decode(run.executionEnvironmentSnapshotJSON).isHost)
        context.insert(run)

        let event = TaskEvent(task: task, type: "test", run: run)
        context.insert(event)

        let artifact = Artifact(task: task, type: "file", path: "/tmp/out.txt")
        context.insert(artifact)

        let template = TaskTemplate(name: "Build", mainGoal: "Build it", workspace: workspace)
        context.insert(template)
        #expect(template.originPackageID == nil)

        let schedule = TaskSchedule(name: "Hourly", workspace: workspace)
        context.insert(schedule)
        #expect(schedule.resolvedRuntimeID == .claudeCode)

        try context.save()

        let workspaces = try context.fetch(FetchDescriptor<Workspace>())
        #expect(workspaces.count == 1)
        #expect(workspaces[0].tasks.count == 1)
        #expect(workspaces[0].skills.count == 1)
        #expect(workspaces[0].connectors.count == 1)
        #expect(workspaces[0].localTools.count == 1)
        #expect(workspaces[0].templates.count == 1)
        #expect(workspaces[0].schedules.count == 1)

        let tasks = try context.fetch(FetchDescriptor<AgentTask>())
        #expect(tasks[0].runs.count == 1)
        #expect(tasks[0].events.count == 1)
        #expect(tasks[0].artifacts.count == 1)
        #expect(tasks[0].skills.count == 1)
    }

    @MainActor
    @Test("Populated SchemaV13 store migrates to V14 with an empty canvas preference")
    func v13StoreMigratesToTaskOwnedCanvasPreference() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-schema-v13-canvas-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let workspaceID: UUID
        let taskID: UUID

        do {
            let oldContainer = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV13.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = oldContainer.mainContext
            let workspace = ASTRASchemaV12RuntimeOnly.Workspace()
            workspace.name = "V13 Workspace"
            workspace.primaryPath = "/tmp/v13-canvas"
            context.insert(workspace)
            let task = ASTRASchemaV12RuntimeOnly.AgentTask()
            task.title = "V13 Task"
            task.goal = "Preserve relationships"
            task.workspace = workspace
            context.insert(task)
            let run = ASTRASchemaV12RuntimeOnly.TaskRun()
            run.task = task
            context.insert(run)
            try context.save()
            workspaceID = workspace.id
            taskID = task.id
        }

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let workspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
        let task = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        #expect(workspace.id == workspaceID)
        #expect(task.id == taskID)
        #expect(task.workspace?.id == workspaceID)
        #expect(task.runs.count == 1)
        #expect(task.rememberedWorkspaceCanvasItemRawValue == nil)
    }

    @MainActor
    @Test("Populated SchemaV15 request migrates to V16 without inventing launch history")
    func v15StoreMigratesToUniversalExecutionRequest() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-schema-v15-request-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let taskID: UUID
        let requestID: UUID
        let eventID = UUID()

        do {
            let oldContainer = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV15.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = oldContainer.mainContext
            let task = ASTRASchemaV14Models.AgentTask()
            task.title = "V15 task"
            task.goal = "Preserve request"
            context.insert(task)
            let request = ASTRASchemaV15Models.TaskTurnRequest()
            request.taskID = task.id
            request.messageEventID = eventID
            request.sequence = 3
            request.stateRawValue = TaskTurnRequestState.waitingForResource.rawValue
            request.blockerSummary = "Waiting before upgrade"
            context.insert(request)
            try context.save()
            taskID = task.id
            requestID = request.id
        }

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let request = try #require(try context.fetch(FetchDescriptor<TaskTurnRequest>()).first)
        #expect(request.id == requestID)
        #expect(request.taskID == taskID)
        #expect(request.messageEventID == eventID)
        #expect(request.sequence == 3)
        #expect(request.state == .waitingForResource)
        #expect(request.blockerSummary == "Waiting before upgrade")
        #expect(request.kind == .followUp)
        #expect(request.runtimeIDSnapshot == nil)
        #expect(request.modelSnapshot == nil)
        #expect(request.tokenBudgetSnapshot == nil)
        #expect(request.executionPolicySnapshot == nil)
        #expect(request.resourceClaims.isEmpty)
    }

    @MainActor
    @Test("Populated SchemaV16 store migrates to V17 with an unknown protocol-marker flag")
    func v16StoreMigratesToUnknownProtocolMarkerFlag() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-schema-v16-marker-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let markerOutput = "ASTRA_EVENT {\"v\":1,\"type\":\"plan.step.completed\"}"
        let runID: UUID

        do {
            let oldContainer = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV16.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = oldContainer.mainContext
            let task = ASTRASchemaV14Models.AgentTask()
            task.title = "V16 task"
            task.goal = "Preserve recovered plan progress"
            context.insert(task)
            let run = ASTRASchemaV14Models.TaskRun()
            run.task = task
            run.output = markerOutput
            context.insert(run)
            try context.save()
            runID = run.id
        }

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let migratedTask = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        let run = try #require(try context.fetch(FetchDescriptor<TaskRun>()).first)
        #expect(run.id == runID)
        #expect(run.output == markerOutput)
        // nil, not false: the lightweight stage cannot scan the blob, and a
        // defaulted false would drop this run from plan recovery.
        #expect(run.hasProtocolEvents == nil)

        // The plan reader must still return the never-scanned row alongside
        // freshly flagged ones, and must exclude proven-clean ones.
        let markerRun = TaskRun(task: migratedTask)
        markerRun.setOutput("ASTRA_EVENT y")
        context.insert(markerRun)
        let cleanRun = TaskRun(task: migratedTask)
        cleanRun.setOutput("plain")
        context.insert(cleanRun)
        try context.save()
        let input = try TaskPlanStateReader.read(taskID: migratedTask.id, modelContext: context)
        #expect(Set(input.recoveryRuns.map(\.id)) == [runID, markerRun.id])
    }

    @MainActor
    @Test("Populated SchemaV17 store migrates to V18 with a nil reasoning-effort override")
    func v17StoreMigratesToNilReasoningEffort() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-schema-v17-reasoning-effort-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let taskID: UUID

        do {
            let oldContainer = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV17.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = oldContainer.mainContext
            let task = ASTRASchemaV17Models.AgentTask()
            task.title = "V17 task"
            task.goal = "Predates reasoning-effort selection"
            task.model = "gpt-5.5"
            context.insert(task)
            try context.save()
            taskID = task.id
        }

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let migratedTask = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        #expect(migratedTask.id == taskID)
        #expect(migratedTask.model == "gpt-5.5")
        // nil, not an inferred value: a pre-V18 task never had a reasoning
        // effort selection, so the provider's own default applies.
        #expect(migratedTask.reasoningEffort == nil)

        migratedTask.reasoningEffort = "high"
        try context.save()
        #expect(migratedTask.reasoningEffort == "high")
    }

    @MainActor
    @Test("Production SchemaV18 store migrates to V19 without losing reasoning selections")
    func v18StoreMigratesToScheduledReasoningEffort() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-schema-v18-reasoning-effort-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let taskID: UUID
        let scheduleID: UUID

        do {
            let oldContainer = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV18.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = oldContainer.mainContext
            let task = ASTRASchemaV18Models.AgentTask()
            task.title = "Production V18 task"
            task.goal = "Keep the selected effort"
            task.model = "gpt-5.5"
            task.reasoningEffort = "high"
            context.insert(task)

            let schedule = ASTRASchemaV18Models.TaskSchedule()
            schedule.name = "Production V18 schedule"
            schedule.model = "gpt-5.5"
            context.insert(schedule)
            try context.save()
            taskID = task.id
            scheduleID = schedule.id
        }

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let task = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        let schedule = try #require(try context.fetch(FetchDescriptor<TaskSchedule>()).first)
        #expect(task.id == taskID)
        #expect(task.reasoningEffort == "high")
        #expect(schedule.id == scheduleID)
        #expect(schedule.model == "gpt-5.5")
        #expect(schedule.reasoningEffort == nil)
    }

    @MainActor
    @Test("Production SchemaV19 store migrates through original V20 to V21 with no activations yet")
    func v19StoreMigratesToPluginActivations() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-schema-v19-accounts-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let workspaceID: UUID
        let connectorID: UUID

        do {
            let oldContainer = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV19.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = oldContainer.mainContext
            let workspace = ASTRASchemaV19Models.Workspace()
            workspace.name = "Production V19 workspace"
            workspace.enabledCapabilityIDs = ["jira-workflow"]
            workspace.enabledGlobalConnectorIDs = ["shared"]
            context.insert(workspace)
            let connector = ASTRASchemaV19Models.Connector()
            connector.name = "Stanford Jira"
            connector.serviceType = "jira"
            connector.workspace = workspace
            context.insert(connector)
            let schedule = ASTRASchemaV19Models.TaskSchedule()
            schedule.reasoningEffort = "high"
            context.insert(schedule)
            try context.save()
            workspaceID = workspace.id
            connectorID = connector.id
        }

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let workspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
        let connector = try #require(try context.fetch(FetchDescriptor<Connector>()).first)
        let schedule = try #require(try context.fetch(FetchDescriptor<TaskSchedule>()).first)
        #expect(workspace.id == workspaceID)
        #expect(workspace.legacyEnabledCapabilityIDs == ["jira-workflow"])
        #expect(workspace.enabledGlobalConnectorIDs == ["shared"])
        #expect(workspace.pluginActivations.isEmpty)
        #expect(try context.fetch(FetchDescriptor<PluginActivation>()).isEmpty)
        #expect(connector.id == connectorID)
        #expect(connector.name == "Stanford Jira")
        #expect(connector.accountBindings.isEmpty)
        #expect(connector.workspace?.id == workspaceID)
        #expect(schedule.reasoningEffort == "high")
    }

    @MainActor
    @Test("Existing V20 account choices and chat history survive main's edits and reopen")
    func existingV20StorePreservesAccountsAndHistory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-existing-v20-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let workspaceID: UUID
        let connectorIDs: [UUID]
        let skillID: UUID
        let taskID: UUID
        let runID: UUID
        let eventID: UUID

        do {
            // Create the original V20 shape without a migration plan, as the
            // existing Dev build did. The fingerprint test pins its identity
            // independently to the metadata observed on disk.
            let container = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV20.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = container.mainContext
            let workspace = ASTRASchemaV20Models.Workspace()
            workspace.name = "Existing V20"
            workspace.primaryPath = "/tmp/existing-v20"
            context.insert(workspace)
            let connectors = ["Research", "Personal"].map { alias in
                let connector = ASTRASchemaV20Models.Connector()
                connector.name = "\(alias) Jira"
                connector.serviceType = "jira"
                connector.accountAlias = alias
                connector.workspace = workspace
                context.insert(connector)
                return connector
            }
            workspace.defaultAccountServiceTypes = ["jira"]
            // Deliberately select the second account; loading must preserve
            // the saved choice rather than infer it from the first connector.
            workspace.defaultAccountConnectorIDs = [connectors[1].id.uuidString]
            let skill = ASTRASchemaV20Models.Skill()
            skill.name = "Legacy namespace"
            skill.workspace = workspace
            context.insert(skill)
            let task = ASTRASchemaV20Models.AgentTask()
            task.title = "Existing chat"
            task.goal = "Preserve history"
            task.workspace = workspace
            task.skills = [skill]
            context.insert(task)
            let run = ASTRASchemaV20Models.TaskRun()
            run.task = task
            run.output = "Saved result"
            context.insert(run)
            let event = ASTRASchemaV20Models.TaskEvent()
            event.task = task
            event.type = "user_message"
            event.payload = "Saved message"
            event.run = run
            context.insert(event)
            try context.save()
            workspaceID = workspace.id
            connectorIDs = connectors.map(\.id)
            skillID = skill.id
            taskID = task.id
            runID = run.id
            eventID = event.id
        }

        try PersistentStoreCompatibilityService.writeMetadata(
            PersistentStoreCompatibilityMetadata(
                schemaVersion: 20, minimumReaderSchemaVersion: 20, channel: "dev",
                appVersion: "0.1.30", appBuild: "10030", gitCommit: "9c2e330b0175",
                bundlePath: "/tmp/ASTRA Dev.app"
            ), for: storeURL
        )
        #expect(PersistentStoreCompatibilityService.assess(
            storeURL: storeURL, latestSupportedSchemaVersion: 19
        ) == .requiresNewerReader(requiredSchemaVersion: 20))
        #expect(PersistentStoreCompatibilityService.assess(
            storeURL: storeURL, latestSupportedSchemaVersion: AppBuildInfo.current.schemaVersion
        ) == .compatible(storeSchemaVersion: 20))

        for pass in 0..<2 {
            let container = try ModelContainer(
                for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = container.mainContext
            let workspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
            let connectors = try context.fetch(FetchDescriptor<Connector>())
            let task = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
            let run = try #require(try context.fetch(FetchDescriptor<TaskRun>()).first)
            let event = try #require(try context.fetch(FetchDescriptor<TaskEvent>()).first)
            #expect(workspace.id == workspaceID)
            #expect(workspace.defaultAccountServiceTypes == ["jira"])
            #expect(workspace.defaultAccountConnectorIDs == [connectorIDs[1].uuidString])
            #expect(connectors.count == 2)
            for (id, alias) in zip(connectorIDs, ["Research", "Personal"]) {
                let connector = try #require(connectors.first { $0.id == id })
                #expect(connector.accountAlias == alias)
                #expect(connector.workspace?.id == workspaceID)
            }
            let skill = try #require(try context.fetch(FetchDescriptor<Skill>()).first { $0.id == skillID })
            #expect(skill.credentialNamespaceID == nil)
            #expect(skill.secretNamespaceID == skillID)
            #expect(task.skills.map(\.id) == [skillID])
            #expect(task.id == taskID)
            #expect(task.workspace?.id == workspaceID)
            #expect(task.title == (pass == 0 ? "Existing chat" : "Edited chat"))
            #expect(run.id == runID)
            #expect(run.task?.id == taskID)
            #expect(run.output == "Saved result")
            #expect(event.id == eventID)
            #expect(event.task?.id == taskID)
            #expect(event.run?.id == runID)
            #expect(event.payload == "Saved message")
            if pass == 0 {
                task.title = "Edited chat"
                WorkspaceCapabilityActivation.mutate(workspace) {
                    $0.recordInstalledPlugin(id: "existing-plugin", version: "1.0.0")
                }
                try context.save()
            } else {
                #expect(workspace.installedVersion(of: "existing-plugin") == "1.0.0")
                #expect(WorkspaceCapabilityActivation.activation(for: "existing-plugin", in: workspace)?.credentialNamespaceSeed == "")
            }
        }
    }

    private func modelDigest(for versionedSchema: any VersionedSchema.Type) throws -> String {
        let metadata = try modelMetadata(for: versionedSchema)
        if let digest = metadata["NSStoreModelVersionHashesDigest"] as? String {
            return digest
        }
        if let digest = metadata["NSStoreModelVersionHashesDigest"] as? Data {
            return digest.base64EncodedString()
        }
        throw CocoaError(.coderInvalidValue)
    }

    private func modelChecksum(for versionedSchema: any VersionedSchema.Type) throws -> String {
        let metadata = try modelMetadata(for: versionedSchema)
        guard let checksum = metadata["NSStoreModelVersionChecksumKey"] as? String else {
            throw CocoaError(.coderInvalidValue)
        }
        return checksum
    }

    private func modelMetadata(
        for versionedSchema: any VersionedSchema.Type
    ) throws -> [String: Any] {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-schema-fingerprint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        var container: ModelContainer? = try ModelContainer(
          for: Schema(versionedSchema: versionedSchema),
          configurations: [ModelConfiguration(url: storeURL)]
        )
        #expect(container != nil)
        container = nil

        return try NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: storeURL)
    }

    @MainActor
    @Test("SchemaV1 store migrates to current runtime and unread fields")
    func legacyStoreMigratesToCurrentFields() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV1.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )

        let oldContext = try #require(oldContainer?.mainContext)
        let oldWorkspace = ASTRASchemaV1.Workspace()
        oldWorkspace.name = "Legacy"
        oldWorkspace.primaryPath = "/tmp/legacy"
        oldContext.insert(oldWorkspace)

        let oldTask = ASTRASchemaV1.AgentTask()
        oldTask.title = "Legacy Task"
        oldTask.goal = "Do work"
        oldTask.workspace = oldWorkspace
        oldContext.insert(oldTask)

        let oldRun = ASTRASchemaV1.TaskRun()
        oldRun.task = oldTask
        oldRun.output = "done"
        oldContext.insert(oldRun)

        let oldSchedule = ASTRASchemaV1.TaskSchedule()
        oldSchedule.name = "Legacy Schedule"
        oldSchedule.goal = "Review"
        oldSchedule.workspace = oldWorkspace
        oldContext.insert(oldSchedule)

        try oldContext.save()
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let tasks = try context.fetch(FetchDescriptor<AgentTask>())
        let migratedTask = try #require(tasks.first)
        #expect(migratedTask.resolvedRuntimeID == .claudeCode)
        #expect(migratedTask.unreadAt == nil)
        #expect((migratedTask.runtimePermissionOpenRequestsJSON ?? "[]") == "[]")
        #expect((migratedTask.runtimePermissionGrantsJSON ?? "[]") == "[]")
        #expect(migratedTask.runtimeExplicitlySelected == false)

        let runs = try context.fetch(FetchDescriptor<TaskRun>())
        let migratedRun = try #require(runs.first)
        #expect(migratedRun.runtimeID == nil)
        #expect(migratedRun.providerSessionId == nil)
        #expect(migratedRun.providerVersion == nil)
        #expect(migratedRun.providerLaunchSignatureJSON == nil)

        let schedules = try context.fetch(FetchDescriptor<TaskSchedule>())
        let migratedSchedule = try #require(schedules.first)
        #expect(migratedSchedule.resolvedRuntimeID == .claudeCode)
    }

    @MainActor
    @Test("Production SchemaV12 migrates to current schema with feedback and runtime state intact")
    func productionV12MigratesToCurrentSchema() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-schema-v12-production-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.store")
        let taskID = UUID(uuidString: "00000000-0000-0000-0000-000000000211")!
        let reportID = UUID(uuidString: "00000000-0000-0000-0000-000000000212")!

        do {
            var oldContainer: ModelContainer? = try ModelContainer(
                for: Schema(versionedSchema: ASTRASchemaV12.self),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = try #require(oldContainer?.mainContext)
            let task = ASTRASchemaV12RuntimeOnly.AgentTask()
            task.id = taskID
            task.title = "Production V12 task"
            task.runtimeID = "cursor_cli"
            task.runtimeExplicitlySelected = true
            context.insert(task)

            let report = ASTRASchemaV12Models.FeedbackReport(
                id: reportID,
                installationID: "installation-v12",
                intendedOutcome: "Preserve feedback",
                actualResult: "Preserved",
                evidenceWindowStart: Date(timeIntervalSince1970: 100),
                evidenceWindowEnd: Date(timeIntervalSince1970: 200),
                consentVersion: "v1"
            )
            report.taskID = taskID.uuidString
            report.localStatusRaw = "queued"
            context.insert(report)
            try context.save()
            oldContainer = nil
        }

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let migratedTask = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        let migratedReport = try #require(try context.fetch(FetchDescriptor<FeedbackReport>()).first)

        #expect(migratedTask.id == taskID)
        #expect(migratedTask.runtimeID == "cursor_cli")
        #expect(migratedTask.runtimeExplicitlySelected)
        #expect(migratedReport.id == reportID)
        #expect(migratedReport.installationID == "installation-v12")
        #expect(migratedReport.localStatusRaw == "queued")
        #expect(try context.fetchCount(FetchDescriptor<PersistentStoreMigrationRecord>()) == 0)
    }

    @MainActor
    @Test("Populated SchemaV11 store migrates to current schema without disturbing relationships")
    func v11StoreMigratesToFeedbackReportTable() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-v11-feedback-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV11.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let oldContext = try #require(oldContainer?.mainContext)
        let workspace = ASTRASchemaV11.Workspace()
        workspace.name = "V11 Workspace"
        workspace.primaryPath = "/tmp/v11-feedback"
        oldContext.insert(workspace)
        let task = ASTRASchemaV11.AgentTask()
        task.title = "V11 Task"
        task.goal = "Preserve me"
        task.workspace = workspace
        oldContext.insert(task)
        let run = ASTRASchemaV11.TaskRun()
        run.task = task
        oldContext.insert(run)
        try oldContext.save()
        let workspaceID = workspace.id
        let taskID = task.id
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let migratedWorkspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
        let migratedTask = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        #expect(migratedWorkspace.id == workspaceID)
        #expect(migratedTask.id == taskID)
        #expect(migratedTask.workspace?.id == workspaceID)
        #expect(migratedTask.runs.count == 1)
        #expect(try context.fetch(FetchDescriptor<FeedbackReport>()).isEmpty)

        let feedback = FeedbackReport(
            installationID: "installation-v1",
            evidenceWindowStart: Date(timeIntervalSince1970: 1_000),
            evidenceWindowEnd: Date(timeIntervalSince1970: 1_900),
            consentVersion: "consent-v1"
        )
        context.insert(feedback)
        try context.save()
        #expect(try context.fetch(FetchDescriptor<FeedbackReport>()).count == 1)
    }

    @MainActor
    @Test("SchemaV2 store migrates to SchemaV3 unread fields")
    func v2StoreMigratesToUnreadFields() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-v2-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV2.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )

        let oldContext = try #require(oldContainer?.mainContext)
        let oldWorkspace = ASTRASchemaV2.Workspace()
        oldWorkspace.name = "Legacy V2"
        oldWorkspace.primaryPath = "/tmp/legacy-v2"
        oldContext.insert(oldWorkspace)

        let oldTask = ASTRASchemaV2.AgentTask()
        oldTask.title = "Legacy V2 Task"
        oldTask.goal = "Do work"
        oldTask.workspace = oldWorkspace
        oldContext.insert(oldTask)

        try oldContext.save()
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let tasks = try context.fetch(FetchDescriptor<AgentTask>())
        let migratedTask = try #require(tasks.first)
        #expect(migratedTask.resolvedRuntimeID == .claudeCode)
        #expect(migratedTask.unreadAt == nil)
    }

    @MainActor
    @Test("SchemaV3 store migrates to SchemaV4 starred workspace field")
    func v3StoreMigratesToStarredWorkspaceField() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-v3-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV3.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )

        let oldContext = try #require(oldContainer?.mainContext)
        let oldWorkspace = ASTRASchemaV3.Workspace()
        oldWorkspace.name = "Legacy V3"
        oldWorkspace.primaryPath = "/tmp/legacy-v3"
        oldContext.insert(oldWorkspace)

        try oldContext.save()
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let workspaces = try context.fetch(FetchDescriptor<Workspace>())
        let migratedWorkspace = try #require(workspaces.first)
        #expect(migratedWorkspace.isStarred == false)
    }

    @MainActor
    @Test("SchemaV4 store migrates to SchemaV5 origin fields")
    func v4StoreMigratesToOriginFields() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-v4-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV4.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )

        let oldContext = try #require(oldContainer?.mainContext)
        let oldWorkspace = ASTRASchemaV4.Workspace()
        oldWorkspace.name = "Legacy V4"
        oldWorkspace.primaryPath = "/tmp/legacy-v4"
        oldContext.insert(oldWorkspace)

        let oldSkill = ASTRASchemaV4.Skill()
        oldSkill.name = "Legacy Skill"
        oldSkill.workspace = oldWorkspace
        oldContext.insert(oldSkill)

        let oldConnector = ASTRASchemaV4.Connector()
        oldConnector.name = "Legacy Connector"
        oldConnector.workspace = oldWorkspace
        oldContext.insert(oldConnector)

        let oldTool = ASTRASchemaV4.LocalTool()
        oldTool.name = "legacy-tool"
        oldTool.workspace = oldWorkspace
        oldContext.insert(oldTool)

        let oldTemplate = ASTRASchemaV4.TaskTemplate()
        oldTemplate.name = "Legacy Template"
        oldTemplate.workspace = oldWorkspace
        oldContext.insert(oldTemplate)

        try oldContext.save()
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        #expect(try context.fetch(FetchDescriptor<Skill>()).first?.originPackageID == nil)
        #expect(try context.fetch(FetchDescriptor<Connector>()).first?.originPackageID == nil)
        #expect(try context.fetch(FetchDescriptor<LocalTool>()).first?.originPackageID == nil)
        #expect(try context.fetch(FetchDescriptor<TaskTemplate>()).first?.originPackageID == nil)
    }

    @MainActor
    @Test("SchemaV5 store migrates to SchemaV6 worktree binding fields")
    func v5StoreMigratesToWorktreeFields() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-v5-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV5.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )

        let oldContext = try #require(oldContainer?.mainContext)
        let oldWorkspace = ASTRASchemaV5.Workspace()
        oldWorkspace.name = "Legacy V5"
        oldWorkspace.primaryPath = "/tmp/legacy-v5"
        oldContext.insert(oldWorkspace)

        let oldTask = ASTRASchemaV5.AgentTask()
        oldTask.title = "Legacy V5 Task"
        oldTask.goal = "Do work"
        oldTask.workspace = oldWorkspace
        oldContext.insert(oldTask)

        try oldContext.save()
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let migratedWorkspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
        #expect(migratedWorkspace.activeWorkingPath == nil)
        #expect(migratedWorkspace.activeExecutionEnvironmentJSON == nil)
        #expect(migratedWorkspace.isUsingWorktree == false)

        let migratedTask = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        #expect(migratedTask.executionRootPath == nil)
        #expect(migratedTask.executionEnvironmentSnapshotJSON == nil)

        let migratedRuns = try context.fetch(FetchDescriptor<TaskRun>())
        #expect(migratedRuns.allSatisfy { $0.executionEnvironmentSnapshotJSON == nil })
    }

    @MainActor
    @Test("Previous schema store migrates to empty pack profile workspace fields")
    func previousSchemaStoreMigratesToEmptyPackProfileWorkspaceFields() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-pack-profile-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV5.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )

        let oldContext = try #require(oldContainer?.mainContext)
        let oldWorkspace = ASTRASchemaV5.Workspace()
        oldWorkspace.name = "Legacy Profile"
        oldWorkspace.primaryPath = "/tmp/legacy-profile"
        oldContext.insert(oldWorkspace)
        try oldContext.save()
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let migratedWorkspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
        #expect(migratedWorkspace.enabledPackIDs.isEmpty)
        #expect(migratedWorkspace.shelfVisibilityOverrideIDs.isEmpty)
        #expect(migratedWorkspace.shelfVisibilityOverrideValues.isEmpty)
        #expect(migratedWorkspace.shelfVisibilityOverrides.isEmpty)
    }

    @MainActor
    @Test("SchemaV9 store migrates directly to empty pack profile workspace fields")
    func v9StoreMigratesToEmptyPackProfileWorkspaceFields() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-v9-pack-profile-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV9.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )

        let oldContext = try #require(oldContainer?.mainContext)
        let oldWorkspace = ASTRASchemaV9.Workspace()
        oldWorkspace.name = "Legacy V9 Profile"
        oldWorkspace.primaryPath = "/tmp/legacy-v9-profile"
        oldContext.insert(oldWorkspace)
        try oldContext.save()
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext
        let migratedWorkspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
        #expect(migratedWorkspace.enabledPackIDs.isEmpty)
        #expect(migratedWorkspace.shelfVisibilityOverrideIDs.isEmpty)
        #expect(migratedWorkspace.shelfVisibilityOverrideValues.isEmpty)
        #expect(migratedWorkspace.shelfVisibilityOverrides.isEmpty)
    }

    @MainActor
    @Test("SchemaV7 store (main's released 10-entity schema) migrates to V8 and gains the 5 Workspace App tables")
    func v7StoreMigratesToWorkspaceAppTables() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-v7-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Write a store at main's V7 (10 core entities, NO Workspace App tables).
        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV7.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let oldContext = try #require(oldContainer?.mainContext)
        let oldWorkspace = ASTRASchemaV7.Workspace()
        oldWorkspace.name = "Legacy V7"
        oldWorkspace.primaryPath = "/tmp/legacy-v7"
        oldContext.insert(oldWorkspace)
        let oldTask = ASTRASchemaV7.AgentTask()
        oldTask.title = "Legacy V7 Task"
        oldTask.goal = "Do work"
        oldTask.workspace = oldWorkspace
        oldContext.insert(oldTask)
        let oldRun = ASTRASchemaV7.TaskRun()
        oldRun.task = oldTask
        oldContext.insert(oldRun)
        try oldContext.save()
        // Capture the id BEFORE tearing down the old container — the model instance is faulted/destroyed
        // once its container is released, so reading `oldWorkspace.id` afterward would crash.
        let oldWorkspaceID = oldWorkspace.id
        oldContainer = nil

        // Reopen at current through the migration plan: the V7 -> V8 lightweight stage must
        // create the 5 additive Workspace App tables while later stages preserve core rows.
        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext

        // Existing core rows survive the migration.
        #expect(try context.fetch(FetchDescriptor<Workspace>()).count == 1)
        #expect(try context.fetch(FetchDescriptor<AgentTask>()).count == 1)

        // The 5 new tables exist (an empty fetch would THROW if the table were missing) and are writable.
        #expect(try context.fetch(FetchDescriptor<WorkspaceApp>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<WorkspaceAppRun>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<WorkspaceAppRunEvent>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<WorkspaceAppDependencyBinding>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<WorkspaceAppAutomationState>()).isEmpty)

        let app = WorkspaceApp(
            workspaceID: oldWorkspaceID,
            logicalID: "legacy-v7-app",
            name: "Migrated App",
            manifestRelativePath: "apps/legacy-v7-app/manifest.json",
            appDirectoryRelativePath: "apps/legacy-v7-app",
            manifestDigest: "deadbeef"
        )
        context.insert(app)
        try context.save()
        let apps = try context.fetch(FetchDescriptor<WorkspaceApp>())
        #expect(apps.count == 1)
        #expect(apps.first?.name == "Migrated App")
    }

    @MainActor
    @Test("SchemaV7 store with a real non-host execution-environment payload survives migration to current byte-identical")
    func v7StoreCarriesNonHostExecutionEnvironmentPayloadThroughMigration() throws {
        // This exercises what the nil-only assertions elsewhere in this file don't: an actual
        // populated WorkspaceExecutionEnvironment (with credential projections) written as JSON
        // before the schema-version boundary, reopened under the current schema, decoded back,
        // and checked for exact equality/round-trip fidelity — not just "field is nil".
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-schema-v7-env-payload-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let gcpADCHostPath = (root.path as NSString).appendingPathComponent(".config/gcloud")
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: gcpADCHostPath),
            withIntermediateDirectories: true
        )

        let nonHostEnvironment = WorkspaceExecutionEnvironment(
            id: "image:legacy-v7-env",
            kind: .dockerImage,
            displayName: "Legacy V7 Environment",
            image: "astra/legacy:v7",
            credentialProjections: [
                ExecutionEnvironmentCredentialProjection.gcpADC(hostPath: gcpADCHostPath)
            ]
        )
        let encodedEnvironmentJSON = try #require(ExecutionEnvironmentStore.encode(nonHostEnvironment))

        let storeURL = root.appendingPathComponent("store.store")
        var oldContainer: ModelContainer? = try ModelContainer(
            for: Schema(versionedSchema: ASTRASchemaV7.self),
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let oldContext = try #require(oldContainer?.mainContext)

        let oldWorkspace = ASTRASchemaV7.Workspace()
        oldWorkspace.name = "Legacy V7 With Environment"
        oldWorkspace.primaryPath = "/tmp/legacy-v7-env"
        oldWorkspace.activeExecutionEnvironmentJSON = encodedEnvironmentJSON
        oldContext.insert(oldWorkspace)

        let oldTask = ASTRASchemaV7.AgentTask()
        oldTask.title = "Legacy V7 Task With Environment"
        oldTask.goal = "Do work in a container"
        oldTask.workspace = oldWorkspace
        oldTask.executionEnvironmentSnapshotJSON = encodedEnvironmentJSON
        oldContext.insert(oldTask)

        let oldRun = ASTRASchemaV7.TaskRun()
        oldRun.task = oldTask
        oldRun.executionEnvironmentSnapshotJSON = encodedEnvironmentJSON
        oldContext.insert(oldRun)

        try oldContext.save()
        oldContainer = nil

        let migratedContainer = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = migratedContainer.mainContext

        let migratedWorkspace = try #require(try context.fetch(FetchDescriptor<Workspace>()).first)
        let migratedTask = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        let migratedRun = try #require(try context.fetch(FetchDescriptor<TaskRun>()).first)

        // The raw JSON string is byte-identical post-migration (lightweight migration must not
        // touch a field it doesn't declare a transform for).
        #expect(migratedWorkspace.activeExecutionEnvironmentJSON == encodedEnvironmentJSON)
        #expect(migratedTask.executionEnvironmentSnapshotJSON == encodedEnvironmentJSON)
        #expect(migratedRun.executionEnvironmentSnapshotJSON == encodedEnvironmentJSON)

        // And it decodes back to the exact same non-host environment, not `.host`.
        let decodedWorkspaceEnvironment = ExecutionEnvironmentStore.decode(migratedWorkspace.activeExecutionEnvironmentJSON)
        let decodedTaskEnvironment = ExecutionEnvironmentStore.decode(migratedTask.executionEnvironmentSnapshotJSON)
        let decodedRunEnvironment = ExecutionEnvironmentStore.decode(migratedRun.executionEnvironmentSnapshotJSON)

        #expect(!decodedWorkspaceEnvironment.isHost)
        #expect(decodedWorkspaceEnvironment == nonHostEnvironment)
        #expect(!decodedTaskEnvironment.isHost)
        #expect(decodedTaskEnvironment == nonHostEnvironment)
        #expect(!decodedRunEnvironment.isHost)
        #expect(decodedRunEnvironment == nonHostEnvironment)
        #expect(decodedTaskEnvironment.credentialProjections?.first?.kind == .gcpADC)
    }
}
