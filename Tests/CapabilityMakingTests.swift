import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

@MainActor
@Suite("Adding and changing a capability of the person", .serialized)
struct CapabilityMakingTests {
    private typealias Fixture = PluginSourceDefinitionOperationTests.Fixture

    private func making(_ env: Fixture) -> CapabilityMaking {
        CapabilityMaking(modelContext: env.context, service: env.service)
    }

    /// With a name of its own: the approvals of all tests are in one place.
    private func form(_ name: String = "Notes " + UUID().uuidString) -> CapabilityForm {
        CapabilityFormTests.form(name)
    }

    private func addWorkspace(_ name: String, _ env: Fixture) throws -> Workspace {
        let path = env.disk.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let workspace = Workspace(name: name, primaryPath: path.path)
        env.context.insert(workspace)
        try env.context.save()
        return workspace
    }

    /// Added, and on in both workspaces.
    private func addedInTwo(
        _ env: Fixture, conflicts: [String]? = nil
    ) async throws -> (package: PluginPackage, workspaces: [Workspace]) {
        let second = try addWorkspace("Second", env)
        var package = try form().package(installed: [])
        package.conflicts = conflicts
        let id = try await making(env).add(package, from: env.workspace)
        let installed = try #require(env.library.installedPackage(id: id))
        for workspace in [env.workspace, second] {
            try env.service.setCapability(installed, on: true, in: workspace, modelContext: env.context)
        }
        return (installed, [env.workspace, second])
    }

    private func change(_ package: PluginPackage, to text: String, installed: [PluginPackage]) throws -> PluginPackage {
        var form = CapabilityForm(editing: package)
        form.instructions = text
        return try form.package(installed: installed)
    }

    private func activation(_ package: PluginPackage, _ workspace: Workspace) -> PluginActivation? {
        WorkspaceCapabilityActivation.activation(for: package.id, in: workspace)
    }

    /// The library and the workspaces have exactly this version, and nothing waits.
    private func isEverywhere(_ package: PluginPackage, _ workspaces: [Workspace], _ env: Fixture) -> Bool {
        env.library.installedPackage(id: package.id)?.version == package.version
            && env.library.stagedPackage(id: package.id) == nil
            && workspaces.allSatisfy { activation(package, $0)?.recordedVersion == package.version }
    }

    // MARK: - Adding

    @Test("A new one is in the list, and on nowhere")
    func add() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let package = try form().package(installed: [])
        let id = try await making(env).add(package, from: env.workspace)
        #expect(id == package.id)
        let installed = try #require(env.library.installedPackage(id: id))
        #expect(installed.name == package.name && installed.skills.first?.behaviorInstructions == "Look in the notes of the team first.")
        #expect(activation(installed, env.workspace) == nil)
        #expect(try env.context.fetchCount(FetchDescriptor<PluginActivation>()) == 0)
    }

    @Test("Before the app quits it is added and changed at once, with the same checks")
    func atOnce() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let new = form()
        let id = try making(env).saveAtOnce(new, from: env.workspace)
        let installed = try #require(env.library.installedPackage(id: id))
        #expect(installed.name == new.name)
        #expect(throws: CapabilityFormError.nameTaken(new.name)) {
            _ = try making(env).saveAtOnce(new, from: env.workspace)
        }

        try env.service.setCapability(installed, on: true, in: env.workspace, modelContext: env.context)
        var edit = CapabilityForm(editing: installed)
        edit.instructions = "Count the files first."
        #expect(try making(env).saveAtOnce(edit, from: env.workspace) == id)
        let changed = try #require(env.library.installedPackage(id: id))
        #expect(changed.skills.first?.behaviorInstructions == "Count the files first.")
        #expect(isEverywhere(changed, [env.workspace], env))
        // The form is from before that change.
        #expect(throws: CapabilityMakingError.changedMeanwhile(new.name)) {
            _ = try making(env).saveAtOnce(edit, from: env.workspace)
        }
    }

    @Test("One that another window added meanwhile is not replaced")
    func addedMeanwhile() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let package = try form().package(installed: [])
        _ = try await making(env).add(package, from: env.workspace)
        await #expect(throws: CapabilityFormError.nameTaken(package.name)) {
            _ = try await making(env).add(package, from: env.workspace)
        }
    }

    @Test("What an earlier one left in a workspace does not come on by itself")
    func leftovers() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let package = try form().package(installed: [])
        let left = PluginActivation(pluginID: package.id)
        env.context.insert(left)
        left.workspace = env.workspace
        try env.context.save()
        await #expect(throws: CapabilityMakingError.leftovers(package.name)) {
            _ = try await making(env).add(package, from: env.workspace)
        }
        #expect(env.library.installedPackage(id: package.id) == nil)
    }

    // MARK: - Changing

    @Test("A change reaches the library, the approval and every workspace")
    func changeEverywhere() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let (package, workspaces) = try await addedInTwo(env)
        try #require(workspaces.allSatisfy { activation(package, $0)?.isEnabled == true })

        let changed = try change(package, to: "Another text.", installed: env.library.installedPackages())
        try await making(env).change(changed, from: env.workspace)

        let installed = try #require(env.library.installedPackage(id: package.id))
        #expect(installed.version == "1.0.1" && installed.skills.first?.behaviorInstructions == "Another text.")
        #expect(env.library.stagedPackage(id: package.id) == nil)
        #expect(!PluginUpdateService.awaitsReview(installed, records: CapabilityApprovalStore().records()))
        for workspace in workspaces {
            let row = try #require(activation(package, workspace))
            #expect(row.isEnabled && row.recordedVersion == "1.0.1" && !row.awaitingUpdate)
            #expect(PluginRuntimeProjection.runnable([installed], in: workspace).map(\.version) == ["1.0.1"])
        }
    }

    @Test("One that is on nowhere is changed in the list alone")
    func changeUnused() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let id = try await making(env).add(try form().package(installed: []), from: env.workspace)
        let package = try #require(env.library.installedPackage(id: id))
        try await making(env).change(try change(package, to: "Another text.", installed: [package]), from: env.workspace)
        #expect(env.library.installedPackage(id: id)?.skills.first?.behaviorInstructions == "Another text.")
        #expect(try env.context.fetchCount(FetchDescriptor<PluginActivation>()) == 0)
    }

    @Test("A workspace that cannot take it stops it for all")
    func refusedByOne() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let other = try form().package(installed: [])
        let (package, workspaces) = try await addedInTwo(env, conflicts: [other.id])
        // The other one comes later, so that nothing refused it.
        _ = try await making(env).add(other, from: env.workspace)
        let row = PluginActivation(pluginID: other.id, recordedVersion: other.version)
        env.context.insert(row)
        row.workspace = workspaces[1]
        try env.context.save()

        let changed = try change(package, to: "Another text.", installed: env.library.installedPackages())
        do {
            try await making(env).change(changed, from: env.workspace)
            Issue.record("The change was taken")
        } catch CapabilityMakingError.refused(let workspace, let reason) {
            #expect(workspace == "Second" && !reason.isEmpty)
        }
        #expect(isEverywhere(package, workspaces, env))
    }

    @Test("An edit of something else is neither saved nor lost with it")
    func otherEdits() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let (package, workspaces) = try await addedInTwo(env)
        let changed = try change(package, to: "Another text.", installed: env.library.installedPackages())
        env.workspace.name = "Not saved yet"
        try await making(env).change(changed, from: env.workspace)
        #expect(env.workspace.name == "Not saved yet")
        let saved = try ModelContext(env.disk.container).fetch(FetchDescriptor<Workspace>()).map(\.name)
        #expect(saved.sorted() == ["Second", "Source operations"])
        #expect(isEverywhere(changed, workspaces, env))
    }

    @Test("An edit of a capability that is not saved comes first")
    func unsavedEdits() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let (package, workspaces) = try await addedInTwo(env)
        let changed = try change(package, to: "Another text.", installed: env.library.installedPackages())
        env.context.insert(PluginActivation(pluginID: "example-unsaved"))
        await #expect(throws: CapabilityMakingError.unsavedEdits) {
            try await making(env).change(changed, from: env.workspace)
        }
        #expect(isEverywhere(package, workspaces, env))
    }

    @Test("A change of an older version does not replace a newer one")
    func changedMeanwhile() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let (package, _) = try await addedInTwo(env)
        let mine = try change(package, to: "Mine.", installed: [package])
        let theirs = try change(package, to: "Theirs.", installed: [package])
        try await making(env).change(theirs, from: env.workspace)
        await #expect(throws: CapabilityMakingError.changedMeanwhile(package.name)) {
            try await making(env).change(mine, from: env.workspace)
        }
        #expect(env.library.installedPackage(id: package.id)?.skills.first?.behaviorInstructions == "Theirs.")
    }

    @Test("Of two changes at the same time, one is saved and the other one hears it")
    func changedAtTheSameTime() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let (package, workspaces) = try await addedInTwo(env)
        let changes = try ["Mine.", "Theirs."].map { try change(package, to: $0, installed: [package]) }
        let tasks = changes.map { changed in
            Task { () -> CapabilityMakingError? in
                do {
                    try await making(env).change(changed, from: env.workspace)
                    return nil
                } catch let error as CapabilityMakingError { return error }
            }
        }
        var answers: [CapabilityMakingError?] = []
        for task in tasks { answers.append(try await task.value) }
        let saved = try #require(answers.firstIndex { $0 == nil })
        #expect(answers.filter { $0 == nil }.count == 1 && answers.contains(.changedMeanwhile(package.name)))
        #expect(env.library.installedPackage(id: package.id)?.skills == changes[saved].skills)
        #expect(isEverywhere(changes[saved], workspaces, env))
    }

    @Test("A version that cannot be read for its review does not stay in the way")
    func reviewFails() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let (package, workspaces) = try await addedInTwo(env)
        let changed = try change(package, to: "Another text.", installed: [package])
        var making = making(env)
        making.reviewStaged = { throw CapabilityLibrary.RemovalError.notInstalled($0) }
        await #expect(throws: CapabilityLibrary.RemovalError.self) { try await making.change(changed, from: env.workspace) }
        #expect(isEverywhere(package, workspaces, env))
        making.reviewStaged = nil
        try await making.change(changed, from: env.workspace)
        #expect(isEverywhere(changed, workspaces, env))
    }

    @Test("A version that waits for a review is not decided by a change")
    func waitingVersion() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let (package, _) = try await addedInTwo(env)
        var imported = package
        imported.version = "3.0.0"
        try #require(try env.importLocal(imported).staged)
        let changed = try change(package, to: "Another text.", installed: [package])
        await #expect(throws: CapabilityMakingError.waitsForReview(package.name)) {
            try await making(env).change(changed, from: env.workspace)
        }
        #expect(env.library.stagedPackage(id: package.id)?.version == "3.0.0")
    }

    @Test("What a source installed is changed in the source")
    func fromSource() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        _ = try env.installApprovedSource()
        var package = try #require(env.library.installedPackage(id: env.id))
        let name = package.name
        package.version = "9.0.0"
        let changed = package
        await #expect(throws: CapabilityMakingError.fromSource(name)) {
            try await making(env).change(changed, from: env.workspace)
        }
        #expect(env.library.installedPackage(id: env.id)?.version == "1.0.0")
    }

    @Test("One that is gone is not made again by a change")
    func gone() async throws {
        let env = try Fixture()
        defer { env.disk.removeFiles() }
        let package = try form().package(installed: [])
        await #expect(throws: CapabilityMakingError.capabilityGone(package.name)) {
            try await making(env).change(package, from: env.workspace)
        }
    }
}
