import AppKit
import SwiftUI

/// The container row of the Environment box, and the one below it that names a
/// problem and its fix. Everything else about the container is inside the row.
struct WorkspaceDockerSectionView: View {
    @ObservedObject var viewModel: WorkspaceDockerViewModel
    @State private var isExpanded = false

    var body: some View {
        if let presentation = viewModel.presentation {
            WorkspaceContainerRows(
                presentation: presentation, isExpanded: $isExpanded,
                onSelect: viewModel.select, onStage: viewModel.selectBuildStage,
                onVerb: { viewModel.setGoogleCloud(connected: $0 == .connectGoogleCloud) },
                onFix: { fix in Task { await viewModel.fix(fix) } }
            )
        }
    }
}

struct WorkspaceContainerRows: View {
    private typealias Layout = WorkspaceRailSectionPresentation.Layout
    typealias Presentation = WorkspaceContainerPresentation

    let presentation: Presentation
    @Binding var isExpanded: Bool
    var onSelect: (String) -> Void = { _ in }
    var onStage: (String) -> Void = { _ in }
    var onVerb: (Presentation.Detail.Verb) -> Void = { _ in }
    var onFix: (Presentation.Fix) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            if let problem = presentation.problem { problemRow(problem) }
            if isExpanded { details }
        }
    }

    private var row: some View {
        HStack(spacing: 6) {
            // Sized first: a long value gives way, never the title. An
            // infinitely wide title would get only its share of the width.
            Button(action: toggle) {
                HStack(spacing: 8) {
                    icon(presentation.isContainer ? "shippingbox" : "desktopcomputer")
                    Text(presentation.title)
                        .font(Stanford.ui(Layout.rowTitleFontSize))
                        .lineLimit(1)
                        .fixedSize()
                }
                .frame(minHeight: Layout.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .help(presentation.help)
            .accessibilityLabel("\(presentation.title): \(presentation.value)")
            .accessibilityHint(isExpanded ? "Hides the container's details" : "Shows the container's details")

            // The empty middle of the row opens it too.
            Color.clear
                .frame(minWidth: 2, maxWidth: .infinity, minHeight: Layout.rowHeight)
                .contentShape(Rectangle())
                .onTapGesture(perform: toggle)
                .layoutPriority(-1)
                .accessibilityHidden(true)

            RailMenuButton(
                title: presentation.value,
                items: presentation.options.map { .init(id: $0.id, title: $0.title, isSelected: $0.isSelected) },
                help: presentation.help, accessibilityLabel: "\(presentation.title): \(presentation.value)", onSelect: onSelect
            )

            Button(action: toggle) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(Stanford.ui(9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 10, height: Layout.rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .padding(.leading, 6)
        .padding(.trailing, 4)
    }

    private func toggle() { isExpanded.toggle() }

    /// The fix's verb is the only thing with colour.
    private func problemRow(_ problem: Presentation.Problem) -> some View {
        HStack(spacing: 8) {
            icon("exclamationmark.triangle")
            Text(problem.title)
                .font(Stanford.ui(Layout.rowTitleFontSize))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 8)
            if problem.isFixing {
                ProgressView().controlSize(.mini)
            } else {
                Button(problem.fix.title) { onFix(problem.fix) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(Stanford.poppy)
                    .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, minHeight: Layout.rowHeight, alignment: .leading)
        .padding(.leading, 6)
        .padding(.trailing, 4)
        .help(problem.detail)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let problem = presentation.problem {
                Text(problem.detail)
                    .font(Stanford.caption(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(14)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 2)
            }
            ForEach(presentation.details) { detail($0) }
            if presentation.isContainer {
                Text("Project commands run in the container. The AI provider and your connected accounts stay on this Mac.")
                    .font(Stanford.caption(11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        .padding(.leading, 6 + Layout.leadingIconFrame + 8)
        .padding(.trailing, 4)
        .padding(.bottom, 8)
    }

    private func detail(_ detail: Presentation.Detail) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Text(detail.key)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                if detail.choices.isEmpty {
                    Text(detail.value).lineLimit(1).truncationMode(.middle)
                } else {
                    RailMenuButton(
                        title: detail.value,
                        items: detail.choices.map { .init(id: $0, title: $0, isSelected: $0 == detail.value) },
                        help: "Build another stage of the Dockerfile", accessibilityLabel: "\(detail.key): \(detail.value)",
                        onSelect: onStage
                    )
                }
                if let verb = detail.verb {
                    Button { onVerb(verb) } label: {
                        Text(verb.title).foregroundStyle(Stanford.lagunita)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel("\(verb.title) \(detail.key)")
                }
            }
            if let note = detail.note {
                Text(note)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(Stanford.caption(11))
        .help(detail.help ?? detail.value)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(Stanford.ui(Layout.leadingIconFontSize, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: Layout.leadingIconFrame)
    }
}

/// A value that opens a menu of alternatives. An AppKit menu behind a plain
/// button, because a SwiftUI `Menu` flattens its label and takes all the width.
struct RailMenuButton: View {
    struct Item: Identifiable, Equatable {
        var id: String
        var title: String
        var isSelected: Bool
    }

    let title: String
    let items: [Item]
    var help: String
    var accessibilityLabel: String
    let onSelect: (String) -> Void

    @State private var anchor: NSView?

    var body: some View {
        Button(action: present) {
            HStack(spacing: 4) {
                Text(title)
                    .font(Stanford.caption(WorkspaceRailSectionPresentation.Layout.rowValueFontSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !items.isEmpty {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(Stanford.ui(9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background { ToolbarMenuAnchorView(anchor: $anchor) }
        .disabled(items.isEmpty)
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }

    private func present() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            let entry = ToolbarClosureMenuItem(title: item.title, systemSymbolName: "") { onSelect(item.id) }
            entry.state = item.isSelected ? .on : .off
            menu.addItem(entry)
        }
        if let anchor {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.minY - 4), in: anchor)
        } else if let event = NSApp.currentEvent, let view = event.window?.contentView {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
    }
}
