import AppKit
import SwiftData
import SwiftUI
import ASTRAModels

/// Text that would be lost if the app quit, a window closed or a workspace went
/// away now, and the question about it.
@MainActor
struct WorkspaceUnsavedWork {
    struct Item {
        /// As it stands in a sentence: “notes.md”, or the context of “Example”.
        let name: String
        var isDocument = false
        /// Stores the text, and says why when it could not.
        let save: @MainActor () -> String?
    }

    struct Failure: Equatable {
        let title: String
        let reason: String
    }

    enum Answer {
        case save
        case discard
        case cancel
    }

    var items: [Item] = []

    var isEmpty: Bool { items.isEmpty }

    // MARK: - What is unsaved

    static func documents(in sessions: [ShelfMarkdownSession]) -> WorkspaceUnsavedWork {
        WorkspaceUnsavedWork(items: sessions.flatMap { session in
            session.documents.filter(\.isDirty).map { document in
                Item(name: "“\(document.title)”", isDocument: true) { [weak session] in
                    guard let session else { return nil }
                    session.saveDocument(document.id)
                    guard let document = session.document(withID: document.id), document.isDirty else { return nil }
                    if document.isChangedOnDisk {
                        return "The file changed on disk since you opened it. Open it here to choose which text to keep."
                    }
                    return document.saveErrorMessage ?? "The file could not be written."
                }
            }
        })
    }

    /// The unsaved text of the Context pages. It lives as long as the app, so
    /// only quitting loses it.
    static func contexts(
        in drafts: WorkspaceContextDraftStore, modelContext: ModelContext
    ) -> WorkspaceUnsavedWork {
        let ids = drafts.workspaceIDsWithUnsavedChanges
        guard !ids.isEmpty, let workspaces = try? modelContext.fetch(FetchDescriptor<Workspace>()) else {
            return WorkspaceUnsavedWork()
        }
        return WorkspaceUnsavedWork(items: workspaces.filter { ids.contains($0.id) }.map { workspace in
            context(of: workspace, draft: drafts.draft(for: workspace),
                    saver: WorkspaceContextSaver(workspace: workspace, modelContext: modelContext))
        })
    }

    static func context(
        of workspace: Workspace, draft: WorkspaceContextDraft, saver: WorkspaceContextSaver
    ) -> Item {
        Item(name: "the context of “\(workspace.name)”") {
            if draft.hasChangedInstructions { saver.saveInstructions(of: draft) }
            if draft.fact?.isChanged == true { saver.saveFact(of: draft) }
            guard draft.hasUnsavedChanges else { return nil }
            if draft.conflictingText != nil {
                return "The saved instructions changed somewhere else. Open Context to choose which text to keep."
            }
            return draft.hasChangedInstructions || draft.fact?.canSave == true
                ? WorkspaceContextSaver.notSaved
                : "A fact there has no text. Open Context to finish or cancel it."
        }
    }

    // MARK: - The question

    var question: String {
        if items.count == 1 { return "Save your changes to \(items[0].name)?" }
        return items.allSatisfy(\.isDocument)
            ? "Save your changes to \(items.count) documents?" : "Save your changes in \(items.count) places?"
    }

    var detail: String {
        items.count == 1
            ? "If you don’t save them, they are lost."
            : "You changed \(names). If you don’t save the changes, they are lost."
    }

    /// For the sheet that already asks whether to archive or delete the workspace.
    var removalNote: String {
        "\(names) \(items.count == 1 ? "has" : "have") changes that are not saved. They are lost unless you save them."
    }

    /// Three names say what it is about, and a longer list is not read.
    private var names: String {
        let shown = items.prefix(3).map(\.name)
        if items.count > 3 { return "\(shown.joined(separator: ", ")) and \(items.count - 3) more" }
        guard shown.count > 1 else { return shown.first ?? "" }
        return "\(shown.dropLast().joined(separator: ", ")) and \(shown[shown.count - 1])"
    }

    /// Saves all of it, also after one that failed. Returns the first failure.
    func save() -> Failure? {
        items.compactMap { item in
            item.save().map { Failure(title: "Your changes to \(item.name) are not saved", reason: $0) }
        }.first
    }

    /// Asks, and returns whether to go on. Text that could not be saved stops it,
    /// as Cancel does.
    func mayGoOn(
        ask: @MainActor (WorkspaceUnsavedWork) -> Answer = WorkspaceUnsavedWork.ask,
        report: @MainActor (Failure) -> Void = WorkspaceUnsavedWork.report,
        onDiscard: @MainActor () -> Void = {}
    ) -> Bool {
        guard !isEmpty else { return true }
        switch ask(self) {
        case .cancel:
            return false
        case .discard:
            onDiscard()
            return true
        case .save:
            guard let failure = save() else { return true }
            report(failure)
            return false
        }
    }

    // MARK: - Quitting, and closing a window

    /// Also for a restart of the Mac and for an update: AppKit takes a false
    /// answer to both of them.
    static func allowsQuitting(
        modelContext: ModelContext?, windows: [NSWindow]? = nil,
        ask: @MainActor (WorkspaceUnsavedWork) -> Answer = WorkspaceUnsavedWork.ask
    ) -> Bool {
        mayLose(typedIn: windows ?? NSApp?.windows ?? [], ask: ask, report: WorkspaceUnsavedWork.report) {
            var work = WorkspaceWindowText(
                documents: ShelfMarkdownSession.inUse, routines: RoutinePagesState.inUse,
                capabilities: CapabilityPagesState.inUse
            ).unsavedWork(modelContext: modelContext)
            if let modelContext { work.items += contexts(in: .shared, modelContext: modelContext).items }
            return work
        }
    }

    /// The text of a Context page is not in the question: it is still there when
    /// a window opens again. Both alerts stand over the window that closes, which
    /// can be behind another one.
    static func allowsClosing(
        _ window: NSWindow?, with text: WorkspaceWindowText, modelContext: ModelContext?,
        ask: @MainActor (WorkspaceUnsavedWork, NSWindow?) -> Answer = { WorkspaceUnsavedWork.ask($0, over: $1) },
        report: @MainActor (Failure, NSWindow?) -> Void = { WorkspaceUnsavedWork.report($0, over: $1) }
    ) -> Bool {
        // A window that is gone can keep its text for a while, and quitting
        // would ask about it again.
        mayLose(
            typedIn: window.map { [$0] } ?? [], ask: { ask($0, window) }, report: { report($0, window) },
            onDiscard: text.discard
        ) {
            text.unsavedWork(modelContext: modelContext)
        }
    }

    /// Both ways pass here. `work` is read after the fields have saved what was
    /// typed in them.
    private static func mayLose(
        typedIn windows: [NSWindow], ask: @MainActor (WorkspaceUnsavedWork) -> Answer,
        report: @MainActor (Failure) -> Void, onDiscard: @MainActor () -> Void = {}, _ work: @MainActor () -> WorkspaceUnsavedWork
    ) -> Bool {
        let returnCursor = WorkspaceFieldEditing.end(in: windows)
        let goesOn = work().mayGoOn(ask: ask, report: report, onDiscard: onDiscard)
        if !goesOn { returnCursor() }
        return goesOn
    }

    // MARK: - Alerts

    static func ask(_ work: WorkspaceUnsavedWork) -> Answer { ask(work, over: NSApp.mainWindow) }

    static func ask(_ work: WorkspaceUnsavedWork, over window: NSWindow?) -> Answer {
        var answer = Answer.cancel
        // A restart of the Mac asks an app that is behind the others.
        NSApp.activate(ignoringOtherApps: true)
        AppAlert(work.question, work.detail) {
            AppAlertButton(work.items.count == 1 ? "Save" : "Save all") { answer = .save }
            AppAlertButton("Don’t save", role: .destructive, shortcut: KeyboardShortcut("d")) { answer = .discard }
            AppAlertButton.cancel
        }.runModal(over: window)
        return answer
    }

    static func report(_ failure: Failure) { report(failure, over: NSApp.mainWindow) }

    static func report(_ failure: Failure, over window: NSWindow?) {
        AppAlert(failure.title, failure.reason).runModal(over: window)
    }
}
