import AppKit
import SwiftData
import ASTRAModels

/// The text that only windows have: of one that closes, or of all of them when
/// the app quits. The owners of the text stay its owners; this asks them.
@MainActor
struct WorkspaceWindowText {
    let documents: [ShelfMarkdownSession]
    let routines: [RoutinePagesState]
    let capabilities: [CapabilityPagesState]

    /// Each kind in the order of its names: the owners come in no order.
    func unsavedWork(modelContext: ModelContext?) -> WorkspaceUnsavedWork {
        var work = WorkspaceUnsavedWork.documents(in: documents).sortedByName
        guard let modelContext else { return work }
        work.items += WorkspaceUnsavedWork.routines(in: routines, modelContext: modelContext).sortedByName.items
        work.items += WorkspaceUnsavedWork.capabilities(in: capabilities) { form, origin in
            let inUse = try modelContext.fetch(FetchDescriptor<Workspace>()).filter(\.isInUse)
            guard let home = inUse.first(where: { $0.id == origin }) ?? inUse.first else {
                throw CapabilityPageProblem.noWorkspace
            }
            return try CapabilityMaking(modelContext: modelContext).saveAtOnce(form, from: home)
        }.sortedByName.items
        return work
    }

    /// After the person said that it can go.
    func discard() {
        documents.forEach { $0.discardUnsavedText() }
        routines.forEach { $0.discardUnsavedText() }
        capabilities.forEach { $0.discardUnsavedText() }
    }
}

extension WorkspaceUnsavedWork {
    fileprivate var sortedByName: WorkspaceUnsavedWork {
        WorkspaceUnsavedWork(items: items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    // MARK: - Routines

    /// The changed text of a routine, and the new routines. Those of a workspace
    /// that was deleted are gone with it.
    static func routines(in states: [RoutinePagesState], modelContext: ModelContext) -> WorkspaceUnsavedWork {
        let ids = states.reduce(into: Set<UUID>()) { $0.formUnion($1.workspaceIDsWithUnsavedText) }
        guard !ids.isEmpty, let workspaces = try? modelContext.fetch(FetchDescriptor<Workspace>()) else {
            return WorkspaceUnsavedWork()
        }
        let editor = RoutineEditor(modelContext: modelContext)
        return WorkspaceUnsavedWork(items: workspaces.filter { $0.isLive && ids.contains($0.id) }.flatMap { workspace in
            states.flatMap { state in
                workspace.schedules.filter { $0.isLive && state.isEdited($0, in: workspace.id) }.map {
                    item(for: $0, of: workspace, in: state, editor: editor)
                } + state.unsavedDrafts(in: workspace.id).map {
                    item(for: $0, of: workspace, in: state, editor: editor)
                }
            }
        })
    }

    private static func item(
        for routine: TaskSchedule, of workspace: Workspace, in state: RoutinePagesState, editor: RoutineEditor
    ) -> Item {
        let asked = routine.requestText
        return Item(name: "the routine “\(routine.name)”") {
            guard routine.isLive, workspace.isLive else { return nil }
            guard routine.requestText == asked else {
                return "Another window has saved another text for it. Open Routines to choose which text to keep."
            }
            let id = workspace.id
            guard RoutinePagesState.canSave(state.request(of: routine, in: id)) else {
                return "It has no request now. Open Routines to finish or cancel your change."
            }
            state.saveRequest(of: routine, in: id, with: editor)
            return state.isEdited(routine, in: id) ? state.failure(in: id) ?? RoutineEditError.notSaved.errorDescription : nil
        }
    }

    private static func item(
        for draft: RoutineDraft, of workspace: Workspace, in state: RoutinePagesState, editor: RoutineEditor
    ) -> Item {
        let typed = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = typed.isEmpty && draft.canSave ? RoutineWords.name(from: draft.request) : typed
        return Item(name: name.isEmpty ? "the new routine in “\(workspace.name)”" : "the new routine “\(name)”") {
            guard workspace.isLive else { return nil }
            guard draft.canSave else { return "It has no request yet. Open Routines to finish or cancel it." }
            guard RoutineNewPage.canSave(draft, now: Date()) else {
                return "Its time has passed. Open Routines to choose another one, or to cancel it."
            }
            let id = workspace.id, task = draft.source?.taskID
            state.saveDraft(from: task, in: workspace, with: editor)
            let isThere = state.unsavedDrafts(in: id).contains { $0.source?.taskID == task }
            return isThere ? state.failure(in: id) ?? RoutineEditError.notSaved.errorDescription : nil
        }
    }

    // MARK: - Capabilities and connections

    /// `save` takes the form and the workspace that the person came from, and
    /// gives the ID of the capability.
    static func capabilities(
        in states: [CapabilityPagesState], save: @escaping @MainActor (CapabilityForm, UUID?) throws -> String
    ) -> WorkspaceUnsavedWork {
        WorkspaceUnsavedWork(items: states.flatMap { state in
            state.unsavedForms.map { route, model in
                Item(name: name(of: model.form)) { self.save(model, at: route, in: state, with: save) }
            } + state.unsavedConnections.map { form in
                // Its page has the key, which nobody else may have.
                Item(name: name(of: form)) {
                    "A connection is saved on its page, with its key. Open All capabilities to finish or cancel it."
                }
            }
        })
    }

    /// Nothing else of a form is in a question: what is typed for a server can
    /// have a key in it.
    private static func name(of form: CapabilityForm) -> String {
        if let editing = form.editing { return "the capability “\(editing.name)”" }
        let name = form.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "the new capability" : "the new capability “\(name)”"
    }

    private static func name(of form: ConnectionForm) -> String {
        if !form.trimmedName.isEmpty { return "the new connection “\(form.trimmedName)”" }
        return form.kind.map { "the new connection to \($0.name)" } ?? "the new connection"
    }

    /// As its page does, where that asks nothing.
    private static func save(
        _ model: CapabilityNewModel, at route: CapabilityRoute, in state: CapabilityPagesState,
        with save: @MainActor (CapabilityForm, UUID?) throws -> String
    ) -> String? {
        let wayOut = "Open All capabilities to finish or cancel it."
        if model.isSaving { return "ASTRA is saving it now. Try again in a moment." }
        if let conflict = model.conflict {
            let what = conflict == .removed ? "removed" : "changed"
            return "It was \(what) in another window. Open All capabilities to copy your text."
        }
        guard model.canSave else {
            let waitsForCheck = model.form.need == .server && model.form.serverFinding == nil
            return "\(waitsForCheck ? "Its server is not checked yet." : "Something is missing.") \(wayOut)"
        }
        var saved: String?
        let reason = CapabilityPageWork(state: state).inPlace { saved = try save(model.form, state.origin?.id) }
        if let saved { state.formSaved(at: route, as: saved) }
        // The way to repair it is on a page that is not open yet.
        if reason != nil, state.failure?.message == reason { state.failure?.isLate = true }
        return reason.map { "\($0) \(wayOut)" }
    }
}

/// A field saves what is typed in it when the keyboard leaves it, and nothing
/// takes the keyboard away when the app quits or a window closes.
@MainActor
enum WorkspaceFieldEditing {
    private struct Field {
        weak var window: NSWindow?
        weak var view: NSView?
        let selection: NSRange
    }

    /// The editor of a document or of a longer text has every key already, and a
    /// web page is not ours: they keep the keyboard.
    /// - Returns: gives the cursor back, for someone who stays.
    static func end(in windows: [NSWindow]) -> () -> Void {
        var fields: [Field] = []
        for window in windows {
            // The text of a field is edited by a view that the window lends it.
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { continue }
            fields.append(Field(window: window, view: editor.delegate as? NSView, selection: editor.selectedRange()))
            window.makeFirstResponder(nil)
        }
        guard !fields.isEmpty else { return {} }
        // SwiftUI tells a field that it lost the keyboard in a later turn.
        for _ in 0..<4 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        return {
            for field in fields {
                guard let window = field.window, let view = field.view, view.window === window,
                      window.firstResponder === window, window.makeFirstResponder(view),
                      let editor = window.firstResponder as? NSTextView,
                      field.selection.upperBound <= (editor.string as NSString).length else { continue }
                editor.setSelectedRange(field.selection)
            }
        }
    }
}
