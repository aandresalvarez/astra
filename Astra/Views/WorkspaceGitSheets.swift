// Modal sheets for the repository of a task: commit composer, pull-request draft,
// and worktree management.

import SwiftUI

// MARK: - Commit sheet

struct CommitSheet: View {
    @ObservedObject var viewModel: WorkspaceGitViewModel
    let onDismiss: () -> Void

    @State private var message = ""
    @State private var includeUnstaged = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(Stanford.ui(15, weight: .semibold))
                    .foregroundStyle(Stanford.interactive)
                Text(viewModel.currentBranch)
                    .font(Stanford.ui(15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    if viewModel.additions > 0 {
                        Text("+\(viewModel.additions)")
                            .font(Stanford.caption(12).weight(.semibold))
                            .foregroundStyle(Stanford.statusHealthy)
                    }
                    if viewModel.deletions > 0 {
                        Text("-\(viewModel.deletions)")
                            .font(Stanford.caption(12).weight(.semibold))
                            .foregroundStyle(Stanford.statusError)
                    }
                }
            }

            TextEditor(text: $message)
                .frame(minHeight: 86)
                .formEditor(placeholder: message.isEmpty ? "Commit message (leave blank to generate)…" : nil)

            Toggle("Include unstaged changes", isOn: $includeUnstaged)
                .font(Stanford.body(12))
                .formCheckbox()

            Divider()

            actionColumn
        }
        .padding(16)
        .frame(width: 380, height: 392)
    }

    // MARK: - Action column

    /// A single full-width column of actions so every label reads in full.
    /// Only the actions that are meaningful for the current state are shown,
    /// with one clear primary action emphasized.
    @ViewBuilder
    private var actionColumn: some View {
        VStack(spacing: 8) {
            if viewModel.hasChanges {
                commitButton(label: "Commit & push", andPush: true, prominent: true)
                    .keyboardShortcut(.return, modifiers: [.command, .shift])

                commitButton(label: "Commit", andPush: false, prominent: false)
                    .keyboardShortcut(.return, modifiers: .command)

                if viewModel.canPush {
                    pushButton(prominent: false)
                }
            } else if viewModel.canPush {
                pushButton(prominent: true)
                    .keyboardShortcut(.return, modifiers: .command)
            }

            Button(action: onDismiss) {
                Text("Cancel").frame(maxWidth: .infinity)
            }
            .buttonStyle(CapabilityButtonStyle(look: .bordered))
            .keyboardShortcut(.cancelAction)
        }
    }

    private func commitButton(label: String, andPush: Bool, prominent: Bool) -> some View {
        Button {
            viewModel.commitFromSheet(message: message, includeUnstaged: includeUnstaged, andPush: andPush)
            onDismiss()
        } label: {
            actionLabel(label, busy: andPush)
        }
        .buttonStyle(CapabilityButtonStyle(look: prominent ? .primary : .bordered))
        .disabled(!viewModel.hasChanges || viewModel.isSyncing || viewModel.isSuggestingCommit)
    }

    private func pushButton(prominent: Bool) -> some View {
        Button {
            viewModel.pushOnly()
            onDismiss()
        } label: {
            actionLabel(viewModel.hasUpstream ? "Push" : "Publish branch", busy: false)
        }
        .buttonStyle(CapabilityButtonStyle(look: prominent ? .primary : .bordered))
        .disabled(!viewModel.canPush || viewModel.isSyncing)
    }

    /// Full-width label that swaps in inline progress while a long-running
    /// commit/suggestion is in flight.
    @ViewBuilder
    private func actionLabel(_ title: String, busy: Bool) -> some View {
        Group {
            if busy && (viewModel.isSyncing || viewModel.isSuggestingCommit) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(viewModel.isSuggestingCommit ? "Generating message…" : "Working…")
                }
            } else {
                Text(title)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - PR draft sheet

struct PRDraftSheet: View {
    let draft: PRSuggestion
    let onCreate: (PRSuggestion) -> Void
    let onOpenInBrowser: (PRSuggestion) -> Void
    let onCancel: () -> Void

    @State private var title: String
    @State private var bodyText: String

    init(
        draft: PRSuggestion,
        onCreate: @escaping (PRSuggestion) -> Void,
        onOpenInBrowser: @escaping (PRSuggestion) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.onCreate = onCreate
        self.onOpenInBrowser = onOpenInBrowser
        self.onCancel = onCancel
        self._title = State(initialValue: draft.title)
        self._bodyText = State(initialValue: draft.body)
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentDraft: PRSuggestion {
        PRSuggestion(title: title, body: bodyText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.pull")
                    .font(Stanford.ui(15, weight: .semibold))
                    .foregroundStyle(Stanford.interactive)
                Text("Open Pull Request")
                    .font(Stanford.ui(15, weight: .bold))
                Spacer()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Title")
                    .font(Stanford.caption(10).weight(.bold))
                    .foregroundStyle(Stanford.textSecondary)
                TextField("Title", text: $title)
                    .formField()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Body")
                    .font(Stanford.caption(10).weight(.bold))
                    .foregroundStyle(Stanford.textSecondary)
                TextEditor(text: $bodyText)
                    .frame(minHeight: 200)
                    .formEditor()
            }

            HStack(spacing: 8) {
                Button("Cancel", action: onCancel)
                    .formButton()
                    .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    onOpenInBrowser(currentDraft)
                } label: {
                    Label("Open in GitHub", systemImage: "arrow.up.right.square")
                }
                .formButton()
                .disabled(trimmedTitle.isEmpty)

                Button {
                    onCreate(currentDraft)
                } label: {
                    Label("Create Pull Request", systemImage: "arrow.triangle.pull")
                }
                .formButton(.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedTitle.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 520, height: 460)
    }
}

// MARK: - Worktree management sheet

/// Create, switch, and remove git worktrees. Switching here only steers where
/// *new* chats run — existing threads stay pinned to the worktree they were
/// created in, which is what makes parallel agent work safe.
struct WorktreeSheet: View {
    @ObservedObject var viewModel: WorkspaceGitViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            createSection

            Divider()

            Text("Worktrees")
                .font(Stanford.caption(10).weight(.bold))
                .foregroundStyle(Stanford.textSecondary)

            worktreeList

            if let error = viewModel.errorMessage {
                Text(error)
                    .font(Stanford.caption(11))
                    .foregroundStyle(Stanford.errorRed)
                    .lineLimit(3)
            }

            Spacer(minLength: 0)

            HStack {
                Text("New chats start in the active location.")
                    .font(Stanford.caption(10))
                    .foregroundStyle(Stanford.textTertiary)
                Spacer()
                Button("Done") { dismiss() }
                    .formButton(.primary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 480, height: 460)
        .appAlert(item: $viewModel.worktreePendingForceRemoval) { worktree in
            AppAlert(
                "Discard uncommitted changes?",
                "\(worktree.displayName) has uncommitted changes. Removing it deletes the checkout on disk. The branch and its commits are kept."
            ) {
                AppAlertButton("Remove anyway", role: .destructive) { viewModel.removeWorktree(worktree, force: true) }
                AppAlertButton.cancel
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.split.2x1")
                .font(Stanford.ui(15, weight: .semibold))
                .foregroundStyle(Stanford.interactive)
            Text("Worktrees")
                .font(Stanford.ui(15, weight: .bold))
            Spacer()
            if viewModel.isSyncing {
                ProgressView().controlSize(.small)
            }
        }
    }

    private var createSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("New worktree")
                .font(Stanford.caption(10).weight(.bold))
                .foregroundStyle(Stanford.textSecondary)
            HStack(spacing: 8) {
                TextField("branch-name", text: $viewModel.newWorktreeBranch)
                    .formField()
                    .controlSize(.small)
                    .onSubmit(create)

                Button(action: create) {
                    Label("Create", systemImage: "plus")
                }
                .formButton()
                .controlSize(.small)
                .disabled(trimmedBranch.isEmpty || viewModel.isSyncing)
            }
            Text("Creates a new branch off \(viewModel.currentBranch.isEmpty ? "HEAD" : viewModel.currentBranch) and focuses new chats on it.")
                .font(Stanford.caption(10))
                .foregroundStyle(Stanford.textTertiary)
        }
    }

    private var worktreeList: some View {
        ScrollView {
            VStack(spacing: 1) {
                ForEach(viewModel.worktrees) { worktree in
                    worktreeRow(worktree)
                }
            }
        }
        .frame(maxHeight: 220)
        .background(Color.primary.opacity(0.015))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func worktreeRow(_ worktree: GitWorktreeInfo) -> some View {
        let isActive = worktree.isPrimary
            ? !viewModel.isUsingWorktree
            : viewModel.activeWorkingPath == worktree.path
        HStack(spacing: 10) {
            Image(systemName: worktree.isPrimary ? "house" : "arrow.triangle.branch")
                .font(Stanford.ui(12, weight: .medium))
                .foregroundStyle(isActive ? Stanford.interactive : Stanford.textSecondary)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(worktree.isPrimary ? "Root" : worktree.displayName)
                    .font(Stanford.body(12.5))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(worktree.path)
                    .font(Stanford.ui(10, design: .monospaced))
                    .foregroundStyle(Stanford.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if isActive {
                Text("Active")
                    .font(Stanford.caption(10).weight(.semibold))
                    .foregroundStyle(Stanford.interactive)
            } else {
                Button("Switch") {
                    if worktree.isPrimary {
                        viewModel.switchToRoot()
                    } else {
                        viewModel.switchWorkingLocation(to: worktree)
                    }
                }
                .buttonStyle(.plain)
                .font(Stanford.caption(11).weight(.medium))
                .foregroundStyle(Stanford.interactive)
            }

            if !worktree.isPrimary {
                Button {
                    attemptRemoval(worktree)
                } label: {
                    Image(systemName: "trash")
                        .font(Stanford.ui(11))
                        .foregroundStyle(viewModel.hasActiveTaskPinned(to: worktree) ? Stanford.textSecondary : Stanford.errorRed)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.hasActiveTaskPinned(to: worktree))
                .help(viewModel.hasActiveTaskPinned(to: worktree)
                      ? "A running task is using this worktree"
                      : "Remove worktree")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var trimmedBranch: String {
        viewModel.newWorktreeBranch.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func create() {
        guard !trimmedBranch.isEmpty else { return }
        viewModel.createWorktree(branch: trimmedBranch)
    }

    /// Removing a clean worktree succeeds immediately; a dirty one routes through
    /// the view model's confirmation state before forcing, so we never silently
    /// discard work.
    private func attemptRemoval(_ worktree: GitWorktreeInfo) {
        viewModel.errorMessage = nil
        viewModel.removeWorktree(worktree, force: false)
    }
}
