import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// The resolver and the prompt read the registry of the app. Each test here
/// runs without a pause on the main thread and removes only what it added.
@Suite("What a task is told about its page", .serialized)
@MainActor
struct TaskPagePromptTests {
    private func withPage(of task: AgentTask, isGiven: Bool = true, _ body: () throws -> Void) rethrows {
        let id = UUID(), registry = ShelfBrowserBridgeRegistry.shared
        registry.update(
            endpoint: "http://127.0.0.1:49152", currentURL: nil, currentTitle: nil, taskID: task.id,
            taskOwnerID: ShelfBrowserOwner(task).modelID, sessionID: id, accessToken: "page", isPresented: false,
            isEnabled: true, isGiven: isGiven
        )
        defer { registry.remove(sessionID: id) }
        try body()
    }

    private func sections(_ task: AgentTask, _ text: String, usesWorkspacePages: Bool = true) -> [String] {
        ShelfBrowserPromptSection.sections(
            for: task, contextText: text, enabledBrowserAdapters: [], runtime: .claudeCode,
            runtimeCapabilityProfile: nil, usesWorkspacePages: usesWorkspacePages
        ).map(\.text)
    }

    @Test("A given page counts also when it is empty, off screen and not in the message")
    func exposure() throws {
        let f = try BrowserOwnerFixture(registry: ShelfBrowserBridgeRegistry())
        f.a.title = "Totals"
        f.a.goal = "Add the numbers"
        withPage(of: f.a, isGiven: false) {
            #expect(!TaskCapabilityResolver.shouldExposeBrowserBridge(for: f.a, contextText: "Add these too"))
        }
        withPage(of: f.a) {
            #expect(TaskCapabilityResolver.shouldExposeBrowserBridge(for: f.a, contextText: "Add these too"))
            #expect(!TaskCapabilityResolver.shouldExposeBrowserBridge(for: f.b, contextText: "Add these too"))
            #expect(!TaskCapabilityResolver.shouldExposeBrowserBridge(
                for: f.a, contextText: "", shelfAvailabilityPolicy: ShelfAvailabilityPolicy(disabledShelfIDs: [.browser])))
        }
    }

    @Test("The prompt of a given page says what is private and what each answer means")
    func givenPage() throws {
        let f = try BrowserOwnerFixture(registry: ShelfBrowserBridgeRegistry())
        try withPage(of: f.a) {
            let text = try #require(sections(f.a, "Add these too").first)
            #expect(text.contains(ShelfBrowserPagePrompt.title))
            for code in ["sign_in_needed", "person_has_control", "person_had_control", "page_gone"] { #expect(text.contains(code)) }
            #expect(text.contains("astra-browser") && !text.contains("Browser Pages:"))
        }
        try withPage(of: f.a, isGiven: false) {
            let text = try #require(sections(f.a, "Read the browser").first)
            #expect(!text.contains(ShelfBrowserPagePrompt.title) && !text.contains("person_has_control"))
        }
    }

    @Test("A task without a page that is asked to use one hears how it gets one")
    func noPage() throws {
        let f = try BrowserOwnerFixture(registry: ShelfBrowserBridgeRegistry())
        #expect(sections(f.a, "Open the website and read the title") == [ShelfBrowserPagePrompt.noPage])
        // The first message is the task itself.
        #expect(sections(f.a, "") == [ShelfBrowserPagePrompt.noPage])
        #expect(sections(f.a, "Thanks, now add the numbers").isEmpty)
        #expect(sections(f.a, "Open the website", usesWorkspacePages: false).isEmpty)
        withPage(of: f.a) { #expect(!sections(f.a, "Open the website").contains(ShelfBrowserPagePrompt.noPage)) }
        f.a.workspace?.enabledPackIDs = ["astra.pack.devops"]
        #expect(sections(f.a, "Open the website").isEmpty)
    }

    @Test("Only words that need a page ask for one")
    func words() {
        for text in ["Use the browser", "Open this WEBSITE.", "What is on the current page?", "click on Save"] {
            #expect(ShelfBrowserPagePrompt.asksForPage(text), "\(text)")
        }
        for text in ["Fill in the table", "Write an email", "", "The browsers of 1995", "Refactor this function"] {
            #expect(!ShelfBrowserPagePrompt.asksForPage(text), "\(text)")
        }
    }

    @Test("Codex waits for a browser command longer than a person may hold the page, and for no other tool")
    func codexLimit() throws {
        let f = try BrowserOwnerFixture(registry: ShelfBrowserBridgeRegistry())
        let browser = try #require(BrowserBridgeMCPProjection.resolvedServer(
            for: f.a, contextText: "", taskEnvironment: ["ASTRA_BROWSER_URL": "http://127.0.0.1:49152"]
        ))
        let config = try #require(CodexMCPConfigRenderer.configArguments(servers: [browser]).last)
        // `astra-browser` gives up after 110 seconds, so that it is the one that says why.
        #expect(config.contains("tool_timeout_sec=120") && 110 > 2 * TaskPageGate.longestWait)
        let other = MCPRuntimeProjection.ResolvedServer(packageID: "files", server: PluginMCPServer(
            id: "files", displayName: "Files", transport: .stdio, command: "/usr/bin/true"
        ))
        #expect(try !#require(CodexMCPConfigRenderer.configArguments(servers: [other]).last).contains("tool_timeout_sec"))
    }
}
