import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The Capabilities, Apps and Routines pages of a workspace.
@Suite("Workspace section pages")
@MainActor
struct WorkspaceSectionPagesTests {
    /// Retained for the process: a released container traps a later suite.
    private static var retained: [ModelContainer] = []

    private static let listSections: [WorkspaceSection] = [.capabilities, .apps, .routines]

    private static func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        retained.append(container)
        return container.mainContext
    }

    private static func makeWorkspace() throws -> Workspace {
        let workspace = Workspace(name: "Section Pages", primaryPath: "/tmp/section-pages/main")
        try makeContext().insert(workspace)
        return workspace
    }

    private static func row(_ id: String) -> WorkspaceHomeCapabilityRow {
        WorkspaceHomeCapabilityRow(id: id, name: id, icon: "", summary: "1 skill")
    }

    // MARK: Apps

    @Test("The row of an app says when it cannot be used, its version, and what it is for")
    func appRows() {
        #expect(WorkspaceAppRowText.detail(status: .published, version: 0, description: " ").isEmpty)
        #expect(WorkspaceAppRowText.detail(status: .published, version: 2, description: "Counts samples")
            == "Version 2 · Counts samples")
        #expect(WorkspaceAppRowText.detail(status: .draft, version: 0, description: "") == "Draft")
        #expect(WorkspaceAppRowText.detail(status: .disabled, version: 1, description: "") == "Disabled · Version 1")
        #expect(WorkspaceAppRowText.detail(status: .blocked, version: 1, description: "Counts samples\n")
            == "Needs setup · Version 1 · Counts samples")
    }

    // MARK: Which page is which

    @Test("Each list section has its own page, and the others have none here")
    func sectionsMapToTheirPage() {
        #expect(WorkspaceSectionPageCopy(.capabilities) == .capabilities)
        #expect(WorkspaceSectionPageCopy(.apps) == .apps)
        #expect(WorkspaceSectionPageCopy(.routines) == .routines)
        for section in WorkspaceSection.allCases where !Self.listSections.contains(section) {
            #expect(WorkspaceSectionPageCopy(section) == nil, "\(section)")
        }
    }

    @Test("Files took the place of Folders, between Apps and Context")
    func filesSection() {
        #expect(WorkspaceSection.files.title == "Files")
        #expect(WorkspaceSection.allCases == [.overview, .tasks, .apps, .files, .context, .capabilities, .routines])
        #expect(WorkspaceSection.visible(hasApps: false).contains(.files))
        #expect(!WorkspaceSection.files.hasComposer)
    }

    // MARK: Words

    @Test("A page says one sentence, with and without a list")
    func everyPageSaysOneSentence() throws {
        for section in Self.listSections {
            let copy = try #require(WorkspaceSectionPageCopy(section))
            // Routines say when they run, and what happens to a late one. With
            // no routine that is as true, and examples say what one can do.
            let isRoutines = section == .routines
            for sentence in [copy.detail(isEmpty: false), copy.detail(isEmpty: true)] {
                #expect(sentence.hasSuffix("."), "\(section): \(sentence)")
                #expect(sentence.filter { $0 == "." }.count == (isRoutines ? 2 : 1), "\(section): \(sentence)")
            }
            #expect((copy.detail(isEmpty: true) == copy.detail(isEmpty: false)) == isRoutines, "\(section)")
            #expect(!copy.addTitle.isEmpty, "\(section)")
        }
    }

    @Test("An empty page offers something, and never reads as unfinished setup")
    func emptyPagesDoNotReadAsUnfinished() throws {
        let empty = try Self.listSections.map { try #require(WorkspaceSectionPageCopy($0)).emptyDetail }
        for sentence in empty {
            let words = Set(sentence.lowercased().split { !$0.isLetter }.map(String.init))
            #expect(words.isDisjoint(with: ["no", "none", "not", "yet", "missing", "setup", "configured", "needs"]), "\(sentence)")
        }
    }

    // MARK: Counts

    @Test("The capabilities count is unknown until the rows are, then includes plugins without a row")
    func capabilitiesCount() throws {
        let workspace = try Self.makeWorkspace()
        workspace.testEnabledCapabilityIDs = ["github", "left-the-library"]

        let unknown = WorkspaceSectionCounts(workspace: workspace, apps: 0, capabilityRows: nil)
        #expect(unknown.capabilities == nil)
        #expect(unknown.bySection.keys.contains(.capabilities) == false)

        let known = WorkspaceSectionCounts(workspace: workspace, apps: 0, capabilityRows: [Self.row("github")])
        #expect(known.capabilities == 2)
        #expect(known.bySection[.capabilities] == 2)
    }

    @Test("The header gets a number for capabilities, apps and routines, and for nothing else")
    func countsPerSection() throws {
        let workspace = try Self.makeWorkspace()
        for name in ["Morning summary", "Weekly check"] {
            workspace.modelContext?.insert(TaskSchedule(name: name, workspace: workspace))
        }

        let counts = WorkspaceSectionCounts(workspace: workspace, apps: 3, capabilityRows: [])
        #expect(counts == WorkspaceSectionCounts(capabilities: 0, apps: 3, routines: 2))
        #expect(counts.bySection == [.capabilities: 0, .apps: 3, .routines: 2])
    }

    // MARK: Folders and servers

    @Test("A folder leaves only after the question is answered, and only that folder")
    func folderRemovalAsksFirst() throws {
        // Not inserted, so the save this schedules finds no workspace to write.
        let workspace = Workspace(name: "Folders", primaryPath: "/tmp/section-pages/main")
        workspace.additionalPaths = ["/tmp/section-pages/data", "/tmp/section-pages/docs"]

        let question = WorkspaceFolderEditing.removal(
            of: "/tmp/section-pages/data", from: workspace, modelContext: try Self.makeContext()
        )
        #expect(question.message.contains("/tmp/section-pages/data"))
        #expect(question.message.contains("not deleted"))
        #expect(workspace.additionalPaths.count == 2)

        question.perform()
        #expect(workspace.additionalPaths == ["/tmp/section-pages/docs"])
    }

    @Test("A server shows its name, or its host, and where it leads")
    func serverText() {
        let named = SSHConnection(name: "Build", host: "build.example.org", user: "dev", remotePath: "/srv/data")
        #expect(WorkspaceRemoteServerText.title(named) == "Build")
        #expect(WorkspaceRemoteServerText.detail(named) == "dev@build.example.org:22  /srv/data")

        let plain = SSHConnection(host: "build.example.org", user: "dev", port: 2222, remotePath: " ")
        #expect(WorkspaceRemoteServerText.title(plain) == "build.example.org")
        #expect(WorkspaceRemoteServerText.detail(plain) == "dev@build.example.org:2222")
    }

    // MARK: Rows

    @Test("A row is 56 points high with a description and 44 without")
    func rowHeights() {
        func height(detail: String, onOpen: (() -> Void)?) -> CGFloat {
            NSHostingView(rootView: WorkspaceSectionRow(
                isFirst: true, symbolName: "folder", title: "Reports", detail: detail, onOpen: onOpen
            ).frame(width: 600)).fittingSize.height
        }
        for onOpen in [nil, {}] as [(() -> Void)?] {
            #expect(height(detail: "", onOpen: onOpen) == WorkspacePageLayout.rowHeight)
            #expect(height(detail: "Every day", onOpen: onOpen) == WorkspacePageLayout.rowHeightWithDetail)
        }
    }
}
