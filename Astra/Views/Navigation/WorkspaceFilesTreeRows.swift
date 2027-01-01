import AppKit
import SwiftUI
import ASTRAPersistence

enum WorkspaceFilesTreeLayout {
    static let folderHeight: CGFloat = 40
    static let rowHeight: CGFloat = 28
    static let hitHeight: CGFloat = 40
    static let footerHeight: CGFloat = 44
    static let groupSpacing: CGFloat = 12
    static let iconWidth: CGFloat = 18
    static let indent: CGFloat = 16
}

/// "Find a file", over the tree.
struct WorkspaceFilesSearchField: View {
    @Binding var text: String
    let place: WorkspaceFilesTreePlace
    let onSubmit: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(Stanford.ui(12))
                .foregroundStyle(Stanford.textTertiary)
                .accessibilityHidden(true)
            TextField("Find a file", text: $text)
                .textFieldStyle(.plain)
                .font(Stanford.ui(13))
                .onSubmit(onSubmit)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(Stanford.ui(12))
                        .foregroundStyle(Stanford.textTertiary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear")
                .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        // On the grey of the page it is a white field; the shelf is white.
        .background(place == .page ? AnyShapeStyle(Stanford.cardBackground)
            : AnyShapeStyle(Color.primary.opacity(Stanford.fillSoft)), in: shape)
    }
}

/// A folder of the workspace, or another heading of the tree.
struct WorkspaceFilesFolderRow: View {
    let title: String
    let detail: String
    let isWarning: Bool
    let symbolName: String
    let help: String
    let isOpen: Bool
    let menu: WorkspaceFilesFolderMenu?
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: symbolName)
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                        .frame(width: WorkspaceFilesTreeLayout.iconWidth)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(Stanford.ui(13, weight: .semibold))
                            .foregroundStyle(Stanford.black)
                            .truncationMode(.middle)
                        Text(detail)
                            .font(Stanford.ui(11))
                            .foregroundStyle(isWarning ? Stanford.statusWarn : Stanford.textSecondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    // An open folder shows it by its files.
                    if !isOpen {
                        Image(systemName: "chevron.right")
                            .font(Stanford.ui(10, weight: .semibold))
                            .foregroundStyle(Stanford.textTertiary)
                    }
                }
                .frame(minHeight: WorkspaceFilesTreeLayout.folderHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title), \(detail)")
            .accessibilityValue(isOpen ? "Open" : "Closed")
            .accessibilityAddTraits(.isButton)

            if let menu {
                Menu { menu } label: { WorkspaceFilesMenuLabel() }
                    .workspaceFilesMenu(help: "Options for \(title)")
            }
        }
        .padding(.leading, 4)
        .contextMenu { if let menu { menu } }
    }
}

/// What a person can do with a folder of the workspace.
struct WorkspaceFilesFolderMenu: View {
    let folder: WorkspaceFilesFolder
    let isFound: Bool
    /// Nil for the main folder, which stays.
    let onRemove: (() -> Void)?

    var body: some View {
        Button("Open in Finder", systemImage: "folder") {
            NSWorkspace.shared.open(URL(fileURLWithPath: folder.path, isDirectory: true))
        }
        .disabled(!isFound)
        Button("Copy folder path", systemImage: "doc.on.doc") {
            WorkspaceFilesPasteboard.copy(folder.path)
        }
        if let onRemove {
            Divider()
            Button("Remove folder…", systemImage: "trash", role: .destructive, action: onRemove)
        }
    }
}

/// A directory or a file.
struct WorkspaceFilesNodeRow: View {
    let row: WorkspaceFilesTreeRow
    let isSelected: Bool
    let onOpenGeneratedFile: ((String) -> Void)?
    let onOpen: () -> Void

    private var node: WorkspaceFileNode { row.node }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Image(systemName: symbolName)
                    .font(node.isDirectory ? Stanford.ui(10, weight: .semibold) : Stanford.ui(12))
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(width: WorkspaceFilesTreeLayout.iconWidth)
                Text(node.name)
                    .font(Stanford.ui(13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(node.isDirectory ? Stanford.textSecondary : Stanford.black)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(row.depth + 1) * WorkspaceFilesTreeLayout.indent)
            .padding(.trailing, 6)
        }
        .buttonStyle(WorkspaceFilesRowButtonStyle(isSelected: isSelected, height: WorkspaceFilesTreeLayout.rowHeight))
        .help(node.path)
        .accessibilityLabel(node.name)
        .accessibilityValue(node.isDirectory ? (row.isOpen ? "Open folder" : "Closed folder") : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu { WorkspaceFilesNodeMenu(node: node, onOpen: onOpen, onOpenGeneratedFile: onOpenGeneratedFile) }
    }

    private var symbolName: String {
        if node.isDirectory { return row.isOpen ? "chevron.down" : "chevron.right" }
        return WorkspaceFilesTree.symbolName(for: node.path)
    }
}

private struct WorkspaceFilesNodeMenu: View {
    let node: WorkspaceFileNode
    let onOpen: () -> Void
    let onOpenGeneratedFile: ((String) -> Void)?

    var body: some View {
        let url = URL(fileURLWithPath: node.path)
        if !node.isDirectory {
            Button("Open", systemImage: "doc.text", action: onOpen)
            if let destination = node.destination, destination != .files, let onOpenGeneratedFile {
                Button(destination.title, systemImage: destination.systemImage) { onOpenGeneratedFile(node.path) }
            }
            Button("Open in default app", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(url) }
        }
        Button("Reveal in Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        Button("Copy path", systemImage: "doc.on.doc") { WorkspaceFilesPasteboard.copy(node.path) }
    }
}

/// A file that a search found, with the folder it is in.
struct WorkspaceFilesHitRow: View {
    let hit: WorkspaceFileHit
    let isSelected: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Image(systemName: hit.symbolName)
                    .font(Stanford.ui(12))
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(width: WorkspaceFilesTreeLayout.iconWidth)
                VStack(alignment: .leading, spacing: 1) {
                    Text(hit.name)
                        .font(Stanford.ui(13, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(Stanford.black)
                    Text(hit.folder)
                        .font(Stanford.ui(11))
                        .foregroundStyle(Stanford.textSecondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
        }
        .buttonStyle(WorkspaceFilesRowButtonStyle(isSelected: isSelected, height: WorkspaceFilesTreeLayout.hitHeight))
        .help(hit.url.path)
        .accessibilityLabel("\(hit.name), \(hit.folder)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A server has nothing to open here: tasks reach it over SSH.
struct WorkspaceFilesServerRow: View {
    let server: SSHConnection

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(WorkspaceRemoteServerText.title(server))
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.black)
            Text(WorkspaceRemoteServerText.detail(server))
                .font(Stanford.ui(11))
                .foregroundStyle(Stanford.textSecondary)
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.leading, WorkspaceFilesTreeLayout.iconWidth + 12)
        .frame(maxWidth: .infinity, minHeight: WorkspaceFilesTreeLayout.hitHeight, alignment: .leading)
        .help(WorkspaceRemoteServerText.detail(server))
        .accessibilityElement(children: .combine)
    }
}

struct WorkspaceFilesNote: View {
    let text: String
    var isWarning = false

    var body: some View {
        Text(text)
            .font(Stanford.ui(12))
            .foregroundStyle(isWarning ? Stanford.statusWarn : Stanford.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, WorkspaceFilesTreeLayout.iconWidth + 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WorkspaceFilesRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    let height: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        RowBody(configuration: configuration, isSelected: isSelected, height: height)
    }

    private struct RowBody: View {
        let configuration: ButtonStyle.Configuration
        let isSelected: Bool
        let height: CGFloat
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous)
            configuration.label
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .background(fill, in: shape)
                .contentShape(shape)
                .onHover { isHovered = $0 }
        }

        private var fill: Color {
            if configuration.isPressed { return Color.primary.opacity(Stanford.fillPressed) }
            if isSelected { return Stanford.selectionFill }
            return isHovered ? Color.primary.opacity(Stanford.fillSoft) : .clear
        }
    }
}

struct WorkspaceFilesMenuLabel: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .font(Stanford.ui(13, weight: .semibold))
            .foregroundStyle(Stanford.interactive)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
    }
}

extension View {
    func workspaceFilesMenu(help: String) -> some View {
        menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(help)
            .accessibilityLabel(help)
    }
}

enum WorkspaceFilesPasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

enum WorkspaceRemoteServerText {
    static func title(_ connection: SSHConnection) -> String {
        connection.name.isEmpty ? connection.host : connection.name
    }

    static func detail(_ connection: SSHConnection) -> String {
        let target = "\(connection.user)@\(connection.host):\(connection.port)"
        let remotePath = connection.remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return remotePath.isEmpty ? target : "\(target)  \(remotePath)"
    }
}
