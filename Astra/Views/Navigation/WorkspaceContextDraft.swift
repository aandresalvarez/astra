import Foundation
import Observation
import ASTRAModels

/// A text view that shows a draft. A draft can be on screen in two windows.
@MainActor
protocol WorkspaceContextDraftEditor: AnyObject {
    /// The text changed somewhere else than in this editor.
    func draftTextWasReplaced()
}

/// The unsaved instructions and the open fact of one workspace. It is the only
/// owner of both: the text view writes into it and never the other way round
/// while someone types.
///
/// The text itself is not observed. Views follow the few values that change
/// what they show, so a key does not run the page's body.
@MainActor
@Observable
final class WorkspaceContextDraft {
    enum SavedPart { case instructions, facts }

    enum Note: Equatable {
        case saved
        /// Kept so that one click brings it back.
        case discarded(String)
    }

    @ObservationIgnored private(set) var text: String
    /// The saved instructions this draft started from.
    @ObservationIgnored private(set) var savedText: String

    @ObservationIgnored private var knownHeadings: [WorkspaceContextMarkdown.Heading]?

    private(set) var hasChangedInstructions = false
    private(set) var isEmpty: Bool
    private(set) var lengthNotice: WorkspaceContextLength.Notice?
    /// The saved instructions when they changed somewhere else while this
    /// draft has changes of its own. Someone has to choose one.
    private(set) var conflictingText: String?
    private(set) var note: Note?
    private(set) var fact: WorkspaceContextFactEdit?
    /// The saves that failed since one of the same worked. The page says so
    /// while there is one.
    private var failures: [SavedPart: Int] = [:]

    @ObservationIgnored fileprivate var onUnsavedChange: ((Bool) -> Void)?
    @ObservationIgnored private var reportedUnsaved = false
    @ObservationIgnored private var editors: [WeakEditor] = []

    private struct WeakEditor {
        weak var editor: (any WorkspaceContextDraftEditor)?
    }

    init(savedText: String) {
        text = savedText
        self.savedText = savedText
        isEmpty = savedText.isEmpty
        lengthNotice = WorkspaceContextLength.notice(for: savedText)
    }

    /// Found once per text: the page asks again whenever its parent changes.
    var headings: [WorkspaceContextMarkdown.Heading] {
        if let knownHeadings { return knownHeadings }
        let headings = WorkspaceContextMarkdown.headings(in: text as NSString)
        knownHeadings = headings
        return headings
    }

    var hasUnsavedChanges: Bool { hasChangedInstructions || fact?.isChanged == true }

    // MARK: - Instructions

    /// What the person typed. `editor` already shows it.
    func edit(_ newText: String, in editor: (any WorkspaceContextDraftEditor)? = nil) {
        if note != nil { note = nil }
        setText(newText, except: editor)
    }

    /// The text to store, or nil when there is nothing to save or someone has to
    /// choose first. `stored` is what the workspace holds now.
    func textToSave(over stored: String) -> String? {
        savedTextChanged(to: stored)
        guard conflictingText == nil, hasChangedInstructions else { return nil }
        return Self.persisted(text)
    }

    /// Ends the draft: `saved` is in the store.
    func didSave(_ saved: String) {
        savedText = saved
        refresh()
        saveWorked(.instructions)
        note = .saved
    }

    /// Goes back to the saved text.
    func cancel() {
        guard hasChangedInstructions else { return }
        discard(for: conflictingText ?? savedText)
    }

    func restoreDiscardedText() {
        guard case .discarded(let discarded) = note else { return }
        note = nil
        setText(discarded, except: nil)
    }

    // MARK: - A change from somewhere else

    /// The workspace holds `stored` now: a save of this draft, or another
    /// window or an import.
    func savedTextChanged(to stored: String) {
        guard stored != (conflictingText ?? savedText) else { return }
        if stored == savedText || Self.persisted(stored) == Self.persisted(text) {
            conflictingText = nil
            savedText = stored
            refresh()
        } else if hasChangedInstructions {
            conflictingText = stored
        } else {
            savedText = stored
            note = nil
            setText(stored, except: nil)
        }
    }

    func useSavedText() {
        guard let conflictingText else { return }
        discard(for: conflictingText)
    }

    /// Keeps the draft. Saving it then replaces the other text.
    func keepDraft() {
        guard let conflictingText else { return }
        savedText = conflictingText
        self.conflictingText = nil
        refresh()
    }

    // MARK: - Facts

    /// Opens a fact, or a new one. An open fact with changes stays: the person
    /// has to save or cancel it first.
    func openFact(_ edit: WorkspaceContextFactEdit) {
        guard fact?.isChanged != true else { return }
        fact = edit
        reportUnsaved()
    }

    func editFact(_ text: String) {
        guard fact != nil, fact?.text != text else { return }
        fact?.text = text
        reportUnsaved()
    }

    func closeFact() {
        fact = nil
        saveWorked(.facts)
        reportUnsaved()
    }

    // MARK: - A save that failed

    var failedSaves: Int { failures.values.reduce(0, +) }

    func saveFailed(_ part: SavedPart) { failures[part, default: 0] += 1 }

    func hideFailedSaves() {
        if !failures.isEmpty { failures = [:] }
    }

    /// Or nothing of it is left to save.
    private func saveWorked(_ part: SavedPart) {
        if failures[part] != nil { failures[part] = nil }
    }

    // MARK: - Editors

    func attach(_ editor: any WorkspaceContextDraftEditor) {
        editors.removeAll { $0.editor == nil || $0.editor === editor }
        editors.append(WeakEditor(editor: editor))
    }

    func detach(_ editor: any WorkspaceContextDraftEditor) {
        editors.removeAll { $0.editor == nil || $0.editor === editor }
    }

    // MARK: - Values

    private func discard(for saved: String) {
        let discarded = text
        savedText = saved
        conflictingText = nil
        saveWorked(.instructions)
        setText(saved, except: nil)
        note = .discarded(discarded)
    }

    private func setText(_ newText: String, except source: (any WorkspaceContextDraftEditor)?) {
        text = newText
        knownHeadings = nil
        refresh()
        for entry in editors where entry.editor !== source || source == nil {
            entry.editor?.draftTextWasReplaced()
        }
    }

    /// Writes only the values that are different: each write runs a body.
    private func refresh() {
        let changed = Self.persisted(text) != Self.persisted(savedText)
        if changed != hasChangedInstructions { hasChangedInstructions = changed }
        if text.isEmpty != isEmpty { isEmpty = text.isEmpty }
        let notice = WorkspaceContextLength.notice(for: text)
        if notice != lengthNotice { lengthNotice = notice }
        reportUnsaved()
    }

    private func reportUnsaved() {
        guard hasUnsavedChanges != reportedUnsaved else { return }
        reportedUnsaved = hasUnsavedChanges
        onUnsavedChange?(reportedUnsaved)
    }

    /// What a save stores.
    private static func persisted(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One draft per workspace. It lives as long as the app, not as long as a page
/// or a window, so text that was not saved is still there after both close.
@MainActor
@Observable
final class WorkspaceContextDraftStore {
    /// The one every window uses. Two stores would be two owners of a draft.
    static let shared = WorkspaceContextDraftStore()

    private(set) var workspaceIDsWithUnsavedChanges: Set<UUID> = []
    @ObservationIgnored private var drafts: [UUID: WorkspaceContextDraft] = [:]

    init() {}

    /// Whether the header of a workspace says "Edited".
    func hasUnsavedChanges(in workspaceID: UUID) -> Bool {
        workspaceIDsWithUnsavedChanges.contains(workspaceID)
    }

    /// Safe to call from a view's body: making a draft changes nothing that a
    /// view observes.
    func draft(for workspace: Workspace) -> WorkspaceContextDraft {
        let id = workspace.id
        if let draft = drafts[id] { return draft }
        let draft = WorkspaceContextDraft(savedText: workspace.instructions)
        draft.onUnsavedChange = { [weak self] unsaved in
            if unsaved {
                self?.workspaceIDsWithUnsavedChanges.insert(id)
            } else {
                self?.workspaceIDsWithUnsavedChanges.remove(id)
            }
        }
        drafts[id] = draft
        return draft
    }
}

/// When the page says how long the instructions are: only near the size a
/// prompt has room for. A longer text is cut at its end.
enum WorkspaceContextLength {
    enum Notice: Equatable {
        case near(count: Int)
        case over(by: Int)
    }

    /// The prompt budget counts four characters as one token, and the heading
    /// that `AgentPromptBuilder` writes above the instructions with them.
    static let limit = PromptContextBudgetProfile.standard.tokenBudget(for: .workspaceInstructions) * 4
        - "Workspace Context:\n".count
    static let noticeStart = limit * 9 / 10

    static func notice(for text: String) -> Notice? {
        // Never fewer bytes than characters, and much cheaper to ask for.
        guard text.utf8.count >= noticeStart else { return nil }
        let count = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        guard count >= noticeStart else { return nil }
        return count > limit ? .over(by: count - limit) : .near(count: count)
    }
}
