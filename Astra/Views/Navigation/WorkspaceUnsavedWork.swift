import AppKit
import SwiftData
import ASTRAModels

/// Text that would be lost if the app quit, a window closed or a workspace went
/// away now, and the question about it. Only with workspace navigation: today's
/// sidebar never asked.
@MainActor
struct WorkspaceUnsavedWork {
    struct Item {
        /// As it stands in a sentence: “notes.md”, or the context of “Example”.
        let name: String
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
                Item(name: "“\(document.title)”") { [weak session] in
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
            return draft.conflictingText == nil
                ? "A fact there has no text. Open Context to finish or cancel it."
                : "The saved instructions changed somewhere else. Open Context to choose which text to keep."
        }
    }

    // MARK: - The question

    var question: String {
        items.count == 1 ? "Save your changes to \(items[0].name)?" : "Save your changes to \(items.count) documents?"
    }

    var detail: String {
        items.count == 1
            ? "If you don’t save them, they are lost."
            : "You changed \(names). If you don’t save the changes, they are lost."
    }

    /// For the question that already asks whether to remove the workspace.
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

    // MARK: - Quitting

    /// Also for a restart of the Mac and for an update: AppKit takes a false
    /// answer to both of them.
    static func allowsQuitting(
        modelContext: ModelContext?,
        isEnabled: Bool = WorkspaceNavigationPreferences.isEnabled(),
        ask: @MainActor (WorkspaceUnsavedWork) -> Answer = WorkspaceUnsavedWork.ask
    ) -> Bool {
        guard isEnabled else { return true }
        var work = documents(in: ShelfMarkdownSession.inUse)
        // The sessions come in no order.
        work.items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let modelContext { work.items += contexts(in: .shared, modelContext: modelContext).items }
        return work.mayGoOn(ask: ask)
    }

    // MARK: - Alerts

    static func ask(_ work: WorkspaceUnsavedWork) -> Answer {
        let alert = NSAlert()
        alert.messageText = work.question
        alert.informativeText = work.detail
        alert.addButton(withTitle: work.items.count == 1 ? "Save" : "Save all")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let discard = alert.addButton(withTitle: "Don’t save")
        discard.hasDestructiveAction = true
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = .command
        // A restart of the Mac asks an app that is behind the others.
        NSApp.activate(ignoringOtherApps: true)
        return switch alert.runModal() {
        case .alertFirstButtonReturn: .save
        case .alertThirdButtonReturn: .discard
        default: .cancel
        }
    }

    static func report(_ failure: Failure) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = failure.title
        alert.informativeText = failure.reason
        alert.runModal()
    }
}
