import AppKit
import SwiftUI
import Testing
@testable import ASTRA

@Suite("Unsent text of the workspace composer", .serialized)
@MainActor
struct WorkspaceComposerDraftStoreTests {
    private let store = WorkspaceComposerDraftStore()
    private let workspace = UUID()

    // MARK: The store

    @Test("Each workspace keeps its own text and files")
    func perWorkspace() {
        let other = UUID()
        store.keep(WorkspaceComposerDraft(text: "Refresh the table", files: ["/tmp/notes.txt"]), for: workspace)
        store.keep(WorkspaceComposerDraft(text: "Fix the build"), for: other)

        #expect(store.draft(for: workspace) == WorkspaceComposerDraft(text: "Refresh the table", files: ["/tmp/notes.txt"]))
        #expect(store.draft(for: other)?.text == "Fix the build")
        #expect(store.draft(for: UUID()) == nil)
    }

    @Test("A cleared composer leaves nothing, and an attachment alone is kept")
    func clearing() {
        store.keep(WorkspaceComposerDraft(text: "Refresh", files: ["/tmp/a.png"]), for: workspace)
        store.keep(WorkspaceComposerDraft(text: "", files: ["/tmp/a.png"]), for: workspace)
        #expect(store.draft(for: workspace)?.files == ["/tmp/a.png"])
        store.keep(WorkspaceComposerDraft(text: " \n"), for: workspace)
        #expect(store.draft(for: workspace) == nil)
    }

    @Test("A text that became a task goes, in its workspace only")
    func sentText() {
        let other = UUID()
        store.keep(WorkspaceComposerDraft(text: "Refresh", files: ["/tmp/a.png"]), for: workspace)
        store.keep(WorkspaceComposerDraft(text: "Fix"), for: other)
        store.textWasSent(from: workspace)
        #expect(store.draft(for: workspace) == nil)
        #expect(store.draft(for: other)?.text == "Fix")
    }

    @Test("A conversation that became a task takes its files, not a text still in the field")
    func conversationBecameTask() {
        store.keep(WorkspaceComposerDraft(text: "One more thing", files: ["/tmp/a.png"]), for: workspace)
        store.conversationBecameTask(in: workspace)
        #expect(store.draft(for: workspace) == WorkspaceComposerDraft(text: "One more thing"))

        store.keep(WorkspaceComposerDraft(files: ["/tmp/a.png"]), for: workspace)
        store.conversationBecameTask(in: workspace)
        #expect(store.draft(for: workspace) == nil)
    }

    // MARK: What is unsent

    @Test("Files that went with a message are not offered again, later ones are")
    func filesOfAConversation() {
        var sentFiles: Set<String> = []
        let typed = WorkspaceComposerContents(text: "Look at this", files: ["/tmp/a.png"], messageCount: 0)
        let sent = WorkspaceComposerContents(text: "", files: ["/tmp/a.png"], messageCount: 1)
        #expect(sent.unsent(after: typed, sentFiles: &sentFiles).isEmpty)

        let reply = WorkspaceComposerContents(text: "And", files: ["/tmp/a.png", "/tmp/b.png"], messageCount: 1)
        #expect(reply.unsent(after: sent, sentFiles: &sentFiles) == WorkspaceComposerDraft(text: "And", files: ["/tmp/b.png"]))

        let restarted = WorkspaceComposerContents(text: "And", files: ["/tmp/a.png"], messageCount: 0)
        #expect(restarted.unsent(after: reply, sentFiles: &sentFiles).files == ["/tmp/a.png"])
    }

    // MARK: A composer on the screen

    @Test("A composer that comes back has the text and the files, and another workspace does not")
    func composerComesBack() async throws {
        let screen = ComposerScreen(store: store)
        defer { screen.tearDown() }
        await screen.show(workspace)
        await screen.edit(text: "Refresh the table", files: ["/tmp/notes.txt"])

        await screen.show(nil)
        #expect(store.draft(for: workspace)?.text == "Refresh the table")
        await screen.show(UUID())
        #expect(screen.contents == WorkspaceComposerContents(text: "", files: [], messageCount: 0))
        await screen.show(workspace)
        #expect(screen.contents == WorkspaceComposerContents(
            text: "Refresh the table", files: ["/tmp/notes.txt"], messageCount: 0
        ))
    }

    @Test("A composer that comes back after a message was sent is empty")
    func sentMessageDoesNotComeBack() async throws {
        let screen = ComposerScreen(store: store)
        defer { screen.tearDown() }
        await screen.show(workspace)
        await screen.edit(text: "Look at this", files: ["/tmp/a.png"])
        await screen.edit(text: "", files: ["/tmp/a.png"], messageCount: 1)
        await screen.show(nil)
        await screen.show(workspace)
        #expect(screen.contents == WorkspaceComposerContents(text: "", files: [], messageCount: 0))
    }

    @Test("A file attached while an answer is on its way is not sent by the answer")
    func answerTakesNoFile() async throws {
        let screen = ComposerScreen(store: store)
        defer { screen.tearDown() }
        await screen.show(workspace)
        await screen.edit(text: "Look at this", files: ["/tmp/a.png"])
        await screen.edit(text: "", files: ["/tmp/a.png"], messageCount: 1)
        await screen.edit(text: "", files: ["/tmp/a.png", "/tmp/b.png"], messageCount: 1)
        await screen.edit(text: "", files: ["/tmp/a.png", "/tmp/b.png"], messageCount: 2)
        #expect(store.draft(for: workspace)?.files == ["/tmp/b.png"])

        // The next message of the person takes it along.
        await screen.edit(text: "", files: ["/tmp/a.png", "/tmp/b.png"], messageCount: 3)
        #expect(store.draft(for: workspace) == nil)
    }

    @Test("A draft that comes back has its text beside the files of its conversation")
    func draftComesBack() async throws {
        store.keep(WorkspaceComposerDraft(text: "And the table", files: ["/tmp/b.png"]), for: workspace)
        let screen = ComposerScreen(store: store)
        defer { screen.tearDown() }
        await screen.show(workspace, files: ["/tmp/a.png"])
        #expect(screen.contents?.text == "And the table")
        #expect(screen.contents?.files == ["/tmp/a.png", "/tmp/b.png"])
    }

    /// `ChatPanelView` loads inside of the modifier. Both orders are right.
    @Test("A file that was not sent is there each time a saved conversation comes back", arguments: [true, false])
    func conversationComesBack(loadsInside: Bool) async throws {
        store.keep(WorkspaceComposerDraft(text: "And the table", files: ["/tmp/b.png"]), for: workspace)
        let screen = ComposerScreen(store: store)
        defer { screen.tearDown() }
        for _ in 0..<2 {
            await screen.show(workspace, loading: WorkspaceComposerContents(text: "", files: ["/tmp/a.png"], messageCount: 3), inside: loadsInside)
            #expect(screen.contents == WorkspaceComposerContents(text: "And the table", files: ["/tmp/a.png", "/tmp/b.png"], messageCount: 3))
            #expect(store.draft(for: workspace)?.files == ["/tmp/b.png"])
            await screen.show(nil)
        }
        // And it goes with the next message.
        await screen.show(workspace, loading: WorkspaceComposerContents(text: "", files: ["/tmp/a.png"], messageCount: 3), inside: loadsInside)
        await screen.edit(text: "", files: ["/tmp/a.png", "/tmp/b.png"], messageCount: 5)
        #expect(store.draft(for: workspace) == nil)
    }

    @Test("A file alone is there again in a saved draft that has nothing of its own", arguments: [true, false])
    func fileOfAnEmptyDraft(loadsInside: Bool) async throws {
        store.keep(WorkspaceComposerDraft(text: "", files: ["/tmp/b.png"]), for: workspace)
        let screen = ComposerScreen(store: store)
        defer { screen.tearDown() }
        for _ in 0..<2 {
            await screen.show(workspace, loading: WorkspaceComposerContents(text: "", files: [], messageCount: 0), inside: loadsInside)
            #expect(screen.contents?.files == ["/tmp/b.png"])
            #expect(store.draft(for: workspace)?.files == ["/tmp/b.png"])
            await screen.show(nil)
        }
        // The person takes it out, and it stays out.
        await screen.show(workspace, loading: WorkspaceComposerContents(text: "", files: [], messageCount: 0), inside: loadsInside)
        await screen.edit(text: "", files: [])
        #expect(screen.contents?.files == [] && store.draft(for: workspace) == nil)
    }

    @Test("What was typed under a task is there again when the task is")
    func taskKeepsItsText() async throws {
        let first = TaskComposerDraft(), again = TaskComposerDraft(), elsewhere = TaskComposerDraft()
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.orderOut(nil) }
        func show(_ draft: TaskComposerDraft, of taskID: UUID, in store: WorkspaceComposerDraftStore?) async {
            host.rootView = AnyView(TaskComposerDraftKeeper(taskID: taskID, draft: draft, files: .constant([]))
                .environment(\.unsentTaskText, store).id(ObjectIdentifier(draft)))
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(10)) }
        }
        let task = UUID()
        await show(first, of: task, in: store)
        first.text = "Also check the totals"
        await show(first, of: task, in: store)
        #expect(store.draft(for: task)?.text == "Also check the totals")
        await show(elsewhere, of: UUID(), in: store)
        #expect(elsewhere.text.isEmpty)
        await show(again, of: task, in: store)
        #expect(again.text == "Also check the totals")

        // Without a store there is nothing to bring back.
        let without = TaskComposerDraft()
        await show(without, of: task, in: nil)
        #expect(without.text.isEmpty)
    }

    @Test("Without a store a composer keeps nothing")
    func noStore() async throws {
        let screen = ComposerScreen(store: nil)
        defer { screen.tearDown() }
        await screen.show(workspace)
        await screen.edit(text: "Refresh", files: [])
        await screen.show(nil)
        await screen.show(workspace)
        #expect(screen.contents?.text.isEmpty == true)
    }
}

/// A composer with the state `ChatPanelView` has, in an offscreen window.
@MainActor
private final class ComposerScreen {
    private let store: WorkspaceComposerDraftStore?
    private let probe = ComposerProbe()
    private let window = NSWindow(
        contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 100),
        styleMask: [.borderless], backing: .buffered, defer: false
    )
    private let host = NSHostingView(rootView: AnyView(EmptyView()))

    var contents: WorkspaceComposerContents? { probe.contents }

    init(store: WorkspaceComposerDraftStore?) {
        self.store = store
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
    }

    /// `loading`: what the composer reads from its draft when it appears.
    func show(
        _ workspaceID: UUID?, files: [String] = [], loading loaded: WorkspaceComposerContents? = nil, inside: Bool = true
    ) async {
        probe.contents = nil
        host.rootView = workspaceID.map { id in
            AnyView(ComposerStandIn(
                slot: store.map { WorkspaceComposerDraftSlot(store: $0, ownerID: id) },
                probe: probe, loaded: loaded, loadsInside: inside, files: files
            ).id(id))
        } ?? AnyView(EmptyView())
        await settle()
    }

    func edit(text: String, files: [String], messageCount: Int = 0) async {
        probe.edit?(WorkspaceComposerContents(text: text, files: files, messageCount: messageCount))
        await settle()
    }

    private func settle() async {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func tearDown() {
        window.contentView = nil
        window.orderOut(nil)
    }
}

@MainActor
private final class ComposerProbe {
    var contents: WorkspaceComposerContents?
    var edit: ((WorkspaceComposerContents) -> Void)?
}

private struct ComposerStandIn: View {
    let slot: WorkspaceComposerDraftSlot?
    let probe: ComposerProbe
    let loaded: WorkspaceComposerContents?
    let loadsInside: Bool
    @State var files: [String] = []

    @State private var text = ""
    /// The person and the assistant in turn.
    @State private var messages: [ChatMessage] = []

    var body: some View {
        let contents = WorkspaceComposerContents(text: text, files: files, messageCount: messages.count)
        Color.clear
            .onAppear {
                probe.edit = {
                    text = $0.text
                    files = $0.files
                    messages = Self.messages($0.messageCount)
                }
            }
            .onChange(of: contents, initial: true) { probe.contents = contents }
            .onAppear { if loadsInside { load() } }
            .keepsUnsentDraft(in: slot, text: $text, files: $files, messages: messages)
            .onAppear { if !loadsInside { load() } }
    }

    private func load() {
        guard let loaded else { return }
        files = loaded.files
        messages = Self.messages(loaded.messageCount)
    }

    private static func messages(_ count: Int) -> [ChatMessage] {
        (0..<count).map { ChatMessage(role: $0.isMultiple(of: 2) ? "user" : "assistant", content: "Example") }
    }
}
