import SwiftUI

/// What a person wrote or attached in a new-task composer and did not send.
struct WorkspaceComposerDraft: Equatable {
    var text = ""
    var files: [String] = []

    var isEmpty: Bool { files.isEmpty && text.allSatisfy(\.isWhitespace) }
}

/// The unsent text of each workspace, for as long as its window is open. A task
/// and a draft have a place of their own, under their own ID, for the message
/// that was typed there.
///
/// A page change removes the composer and what it holds, so the text needs an
/// owner that stays. It is a plain class on purpose: it is written on each key,
/// and a view that observed it would run again each time. Only a composer that
/// appears reads it.
///
/// It keeps the paths of the attachments and not the files. A pasted file lies
/// in the temporary folder, where nothing in ASTRA deletes it.
@MainActor
final class WorkspaceComposerDraftStore {
    private var drafts: [UUID: WorkspaceComposerDraft] = [:]

    func draft(for workspaceID: UUID) -> WorkspaceComposerDraft? {
        drafts[workspaceID]
    }

    func keep(_ draft: WorkspaceComposerDraft, for workspaceID: UUID) {
        drafts[workspaceID] = draft.isEmpty ? nil : draft
    }

    /// The text became a task, or opened something else, and left with its files.
    ///
    /// The composer empties its field too, but it can leave the screen in the
    /// same update, before it reports the change.
    func textWasSent(from workspaceID: UUID) {
        drafts[workspaceID] = nil
    }

    /// The conversation became a task. Its files went along; a text that was
    /// still in the field did not.
    func conversationBecameTask(in workspaceID: UUID) {
        guard var draft = drafts[workspaceID] else { return }
        draft.files = []
        keep(draft, for: workspaceID)
    }
}

/// The place of one workspace, task or draft in the store, for the composer
/// that uses it.
struct WorkspaceComposerDraftSlot {
    let store: WorkspaceComposerDraftStore
    let ownerID: UUID
}

private struct UnsentTaskTextKey: EnvironmentKey {
    static let defaultValue: WorkspaceComposerDraftStore? = nil
}

extension EnvironmentValues {
    /// Keeps what was typed under a task when the window shows something else,
    /// which archiving its workspace does too.
    var unsentTaskText: WorkspaceComposerDraftStore? {
        get { self[UnsentTaskTextKey.self] }
        set { self[UnsentTaskTextKey.self] = newValue }
    }
}

/// Behind the composer of a task. It reads the text in its own body, so a key
/// runs this and never the page of the task.
struct TaskComposerDraftKeeper: View {
    let taskID: UUID
    let draft: TaskComposerDraft
    @Binding var files: [String]
    @Environment(\.unsentTaskText) private var store

    var body: some View {
        Color.clear.keepsUnsentDraft(
            in: store.map { WorkspaceComposerDraftSlot(store: $0, ownerID: taskID) },
            text: Bindable(draft).text, files: $files, messages: []
        )
    }
}

/// What the composer holds after a change, compared as one value: a message
/// that is sent changes the text and the conversation in the same update.
struct WorkspaceComposerContents: Equatable {
    var text: String
    var files: [String]
    /// The messages of the person. An answer takes no file along: the next one
    /// can already be attached when it comes.
    var messageCount: Int

    /// The part to keep, and the files that belong to the conversation now.
    ///
    /// Attachments stay in the composer after a message is sent, because each
    /// message can use them. They are saved with the conversation, so an empty
    /// composer must not offer them a second time.
    ///
    /// `returning`: files that came back in this change. They are unsent, also
    /// when a saved conversation loads in it and puts its own files there.
    func unsent(
        after previous: WorkspaceComposerContents, returning: [String] = [], sentFiles: inout Set<String>
    ) -> WorkspaceComposerDraft {
        if messageCount != previous.messageCount {
            sentFiles = messageCount == 0 ? [] : Set(files).subtracting(returning)
        }
        let all = files + returning.filter { !files.contains($0) }
        return WorkspaceComposerDraft(text: text, files: all.filter { !sentFiles.contains($0) })
    }
}

extension View {
    /// Gives a composer its unsent text back when it appears, and keeps the
    /// store up to date. Without a slot it changes nothing.
    @ViewBuilder
    func keepsUnsentDraft(
        in slot: WorkspaceComposerDraftSlot?,
        text: Binding<String>,
        files: Binding<[String]>,
        messages: [ChatMessage]
    ) -> some View {
        if let slot {
            modifier(WorkspaceComposerDraftKeeper(
                slot: slot, text: text, files: files,
                messageCount: messages.filter { $0.role == "user" }.count
            ))
        } else {
            self
        }
    }
}

private struct WorkspaceComposerDraftKeeper: ViewModifier {
    let slot: WorkspaceComposerDraftSlot
    @Binding var text: String
    @Binding var files: [String]
    let messageCount: Int

    @State private var sentFiles: Set<String> = []
    @State private var returning: [String] = []

    /// A draft that loads can leave the composer as it was. `returning` is part
    /// of it, so that the files come back then too.
    private struct Watched: Equatable {
        var contents: WorkspaceComposerContents
        var returning: [String]
    }

    func body(content: Content) -> some View {
        content
            .onAppear(perform: restore)
            .onChange(of: Watched(
                contents: WorkspaceComposerContents(text: text, files: files, messageCount: messageCount), returning: returning
            )) { old, state in
                let new = state.contents
                var sent = sentFiles
                slot.store.keep(new.unsent(after: old.contents, returning: state.returning, sentFiles: &sent), for: slot.ownerID)
                if sent != sentFiles { sentFiles = sent }
                guard !state.returning.isEmpty else { return }
                // A saved draft loads after `restore`, and its files replaced
                // these.
                files = new.files + state.returning.filter { !new.files.contains($0) }
                returning = []
            }
    }

    private func restore() {
        guard text.isEmpty, let draft = slot.store.draft(for: slot.ownerID) else { return }
        text = draft.text
        // A draft comes with the files of its conversation.
        returning = draft.files.filter { !files.contains($0) }
        files += returning
    }
}
