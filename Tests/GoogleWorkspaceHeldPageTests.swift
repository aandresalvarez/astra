import Foundation
import Testing
@testable import ASTRA

/// A workflow of many steps, when the page is not for it any more in the middle.
@Suite("A Google workflow in a page that the person needs")
@MainActor
struct GoogleWorkspaceHeldPageTests {
    /// A document that only counts what is done to it.
    @MainActor
    private final class Document {
        var steps: [String] = []
        var saved: [String: Any] = ["ok": true, "saved": true]
        var held: [String: Any]?
        /// The step that ends because the person took the page.
        var lostAt: String?

        private func step(_ name: String) throws -> String {
            if lostAt == name { throw ShelfBrowserPageLease.TakenOver() }
            steps.append(name)
            return #"{"ok":true}"#
        }

        var adapter: GoogleWorkspaceBrowserWorkflowAdapter {
            GoogleWorkspaceBrowserWorkflowAdapter(context: GoogleWorkspaceBrowserWorkflowContext(
                currentURL: { "https://docs.google.com/document/d/example/edit" }, pageTitle: { "Example" },
                engine: { .controlled }, isUsingControlledBrowser: { true }, isGoogleDocsEditor: { true },
                isGoogleWorkspaceEditor: { true }, canUseGoogleDriveOpen: { true }, updateLastPageReadState: { _ in },
                ensureControlledBrowserForGoogleWorkspaceAction: { _, _ in nil }, logBrowserAction: { _, _, _, _, _, _ in },
                navigateForBridge: { _, _ in [:] }, waitForNavigationSettle: { _, _ in [:] },
                rawSnapshotObject: { [self] in _ = try step("look"); return [:] },
                snapshot: { [self] _, _, _ in try step("look") }, readPage: { _, _, _ in [:] },
                waitSaved: { [self] _, _ in _ = try step("saved"); return saved },
                verifyText: { [self] _, _ in _ = try step("verify"); return ["ok": true] },
                heldAnswer: { [self] in held }, findControl: { _, _, _ in [:] }, clickControl: { _, _, _ in [:] },
                browserAdapterDisabledResponse: { _, _ in [:] },
                click: { [self] _, _, _, _, _, _, _, _, _ in try step("click") },
                doubleClick: { [self] _, _, _, _, _, _, _, _, _ in try step("open") },
                type: { [self] _, _, _, _, _, _, _ in try step("type") },
                keypress: { [self] _, _, _ in try step("key") }, insertText: { [self] _ in try step("insert") }
            ))
        }
    }

    @Test("After the page asks for a sign-in nothing more is typed, and the agent reads that a part is done",
          arguments: [false, true])
    func signIn(isAnswerOfAStep: Bool) async throws {
        let document = Document()
        if isAnswerOfAStep { document.saved = TaskPageHold.signIn.answer } else { document.held = TaskPageHold.signIn.answer }
        let answer = try await document.adapter.googleDocsInsert(text: "New", verifyText: "New", waitSaved: true)
        #expect(document.steps == ["click", "insert", "saved"])
        #expect(answer["ok"] as? Bool == false && answer["error"] as? String == "sign_in_needed")
        let message = try #require(answer["message"] as? String)
        #expect(message.hasPrefix(TaskPageHold.signIn.message) && message.hasSuffix(TaskPageAnswers.partIsDone))
    }

    @Test("A page that is taken over ends the workflow where it is")
    func takenOver() async {
        let document = Document()
        document.lostAt = "saved"
        await #expect(throws: ShelfBrowserPageLease.TakenOver.self) {
            try await document.adapter.googleDocsInsert(text: "New", verifyText: "New", waitSaved: true)
        }
        #expect(document.steps == ["click", "insert"])
    }

    @Test("Only what the page itself says ends a workflow")
    func otherErrors() {
        for code in ["page_gone", "person_has_control", "person_had_control", "sign_in_needed"] {
            #expect(TaskPageAnswers.stops(["ok": false, "error": code]))
        }
        #expect(!TaskPageAnswers.stops(["ok": false, "error": "saved_indicator_not_found"]) && !TaskPageAnswers.stops(["ok": true]))
    }
}
