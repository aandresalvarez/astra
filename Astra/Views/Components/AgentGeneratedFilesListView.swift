import AppKit
import SwiftUI
import ASTRACore

/// How many rows the generated-files card lays out. The card is an eager stack
/// inside a transcript bubble, and its input is the whole task folder, so it
/// expands inline only while the list is short; a longer list opens the details
/// of the task, where the rows are lazy.
enum AgentGeneratedFilesListPresentation {
    static let collapsedRowLimit = 6
    static let expandedRowLimit = 50
    /// Up to this many files are named in the conversation; more are one
    /// line with a count, opened on request.
    static let inlineFileLimit = 2

    static func summary(pathCount: Int) -> String {
        "\(pathCount.formatted()) files"
    }

    enum Overflow: Equatable {
        case allShown
        /// The rest fits in the card: "Show all" expands it.
        case expandInline
        /// Too many rows for the bubble: show the task details instead.
        case showDetails
    }

    static func visiblePaths(_ paths: [String], isExpanded: Bool) -> ArraySlice<String> {
        isExpanded && paths.count <= expandedRowLimit ? paths[...] : paths.prefix(collapsedRowLimit)
    }

    static func overflow(pathCount: Int, visibleCount: Int) -> Overflow {
        guard pathCount > visibleCount else { return .allShown }
        return pathCount <= expandedRowLimit ? .expandInline : .showDetails
    }

    static func detailsTitle(pathCount: Int) -> String {
        "Show all \(pathCount.formatted()) in Details"
    }
}

/// Generated-files attachment list rendered for a finished agent turn. Pulled
/// into its own struct so the parent bubble does not re-evaluate this `ForEach`
/// each time unrelated bubble state changes.
///
/// It reads as lines of the conversation, not as a card: one or two files are
/// named, each on a line that opens it; more are one line with a count that
/// opens the list. The task's details hold the same files, so nothing is lost
/// while the line is closed.
///
/// Per body pass it touches only the visible rows and the count. Anything a
/// row needs from the whole list comes precomputed on the listing: recounting
/// basenames per row cost ~0.8 s a pass on a 31,774-file task folder.
struct AgentGeneratedFilesListView: View {
    let listing: TaskGeneratedFileListing
    let onOpen: ((String) -> Void)?
    /// Nil where the task has no details to show.
    let onShowDetails: (() -> Void)?
    @State private var isExpanded = false
    @State private var isOpen = false

    var body: some View {
        let pathCount = listing.paths.count
        let isCounted = pathCount > AgentGeneratedFilesListPresentation.inlineFileLimit
        let visiblePaths = AgentGeneratedFilesListPresentation.visiblePaths(listing.paths, isExpanded: isExpanded)
        VStack(alignment: .leading, spacing: 4) {
            if isCounted {
                Button {
                    isOpen.toggle()
                } label: {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "doc.text")
                            .font(Stanford.ui(11, weight: .medium))
                            .frame(width: 14)
                            .padding(.top, 2)
                        Text(AgentGeneratedFilesListPresentation.summary(pathCount: pathCount))
                            .font(Stanford.chatMeta(12))
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(Stanford.ui(9, weight: .semibold))
                            .padding(.top, 4)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Stanford.coolGrey)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AgentGeneratedFilesListPresentation.summary(pathCount: pathCount))
                .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("AgentGeneratedFilesLine")
            }

            if !isCounted || isOpen {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(visiblePaths), id: \.self) { path in
                        fileRow(path)
                    }

                    switch AgentGeneratedFilesListPresentation.overflow(pathCount: pathCount, visibleCount: visiblePaths.count) {
                    case .allShown:
                        EmptyView()
                    case .expandInline:
                        overflowButton("Show all") { isExpanded = true }
                    case .showDetails:
                        if let onShowDetails {
                            overflowButton(AgentGeneratedFilesListPresentation.detailsTitle(pathCount: pathCount),
                                           action: onShowDetails)
                                .help("Show the task details")
                        }
                    }
                }
                // Under the counted line's text: its icon column plus spacing.
                .padding(.leading, isCounted ? 21 : 0)
            }
        }
        .padding(.vertical, 2)
    }

    private func fileRow(_ path: String) -> some View {
        Button {
            if let onOpen {
                onOpen(path)
            } else {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }
        } label: {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: Formatters.fileIcon(for: path))
                    .font(Stanford.ui(11, weight: .medium))
                    .foregroundStyle(Stanford.coolGrey)
                    .frame(width: 14)
                    .padding(.top, 2)
                Text(TaskFileIndex.displayName(for: path, duplicateBasenames: listing.duplicateBasenames))
                    .font(Stanford.chatMeta(12))
                    .foregroundStyle(Stanford.interactive)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(TaskGeneratedFiles.shelfDestination(for: path)?.title ?? "Open file")
    }

    private func overflowButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Stanford.caption(12).weight(.medium))
                .foregroundStyle(Stanford.interactive)
        }
        .buttonStyle(.plain)
    }
}
