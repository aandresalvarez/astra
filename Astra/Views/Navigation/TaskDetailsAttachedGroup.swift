import AppKit
import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// The files and folders that the person gave to the task.
struct TaskDetailsAttachedGroup: View {
    let task: AgentTask
    let loader: TaskDetailsOutputsLoader
    let relay: TaskDetailsRelay

    @Environment(\.modelContext) private var modelContext
    @Environment(\.isWorkspaceArchived) private var isArchived
    @State private var showsAll = false

    var body: some View {
        if task.isLive, let attached = loader.files(of: task)?.attached {
            // One that was taken away is gone before the files are read again.
            let inputs = Set(task.inputs)
            let attachments = attached.filter { !$0.isInput || inputs.contains($0.path) }
            if !attachments.isEmpty { group(attachments) }
        }
    }

    private func group(_ attachments: [TaskDetailsAttachment]) -> some View {
        let count = TaskDetailsShortList.visibleCount(
            of: attachments.count, limit: TaskDetailsShortList.attachmentLimit, showsAll: showsAll
        )
        return TaskDetailsGroup(title: "Attached") {
            ForEach(attachments.prefix(count)) { attachment in
                TaskDetailsAttachmentRow(
                    attachment: attachment,
                    open: { open(attachment) },
                    remove: attachment.canBeRemoved(isDraft: task.status == .draft, isArchived: isArchived)
                        ? { remove(attachment) } : nil
                )
            }
            if count < attachments.count {
                TaskDetailsShowAllButton(count: attachments.count) { showsAll = true }
            }
        }
    }

    /// A folder can have the name of a file, and the shelf shows only files.
    private func open(_ attachment: TaskDetailsAttachment) {
        if attachment.isFolder {
            NSWorkspace.shared.open(URL(fileURLWithPath: attachment.filePath))
        } else {
            relay.actions.openOutput(attachment.filePath)
        }
    }

    private func remove(_ attachment: TaskDetailsAttachment) {
        guard task.isLive else { return }
        task.inputs = ComposerAttachments.inputs(task.inputs, removing: attachment.path)
        WorkspacePersistenceCoordinator.saveAndAutoExport(
            workspace: task.workspace, modelContext: modelContext, taskID: task.id,
            auditFields: ["operation": "task_input_removed", "was_missing": String(attachment.isMissing)]
        )
        loader.taskChanged(task)
    }
}

private struct TaskDetailsAttachmentRow: View {
    let attachment: TaskDetailsAttachment
    let open: () -> Void
    /// Nil for what stays: see `TaskDetailsAttachment.canBeRemoved`.
    let remove: (() -> Void)?

    @State private var isHovered = false
    @FocusState private var isRemoveFocused: Bool

    var body: some View {
        Button(action: open) {
            TaskDetailsRow(
                symbolName: attachment.symbolName, title: attachment.name, titleTruncation: .middle,
                value: attachment.isMissing ? "Missing" : "", valueColor: Stanford.statusError
            )
            .padding(.trailing, showsRemove ? 22 : 0)
        }
        .buttonStyle(TaskDetailsRowButtonStyle())
        .disabled(attachment.isMissing)
        .overlay(alignment: .trailing) {
            // There also while nobody sees it, so that the keyboard gets to it.
            if let remove {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(Stanford.ui(12))
                        .foregroundStyle(showsRemove ? Stanford.textTertiary : Color.clear)
                        .frame(width: 22, height: 22, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($isRemoveFocused)
                .help(Self.removeHelp)
                .accessibilityLabel("Remove \(attachment.name) from this chat")
            }
        }
        .onHover { isHovered = $0 }
        .help(attachment.help)
    }

    /// A missing file is there only to be taken away.
    private var showsRemove: Bool { remove != nil && (isHovered || isRemoveFocused || attachment.isMissing) }

    private static let removeHelp = "Leave this file out of the next messages. It stays on disk."
}
