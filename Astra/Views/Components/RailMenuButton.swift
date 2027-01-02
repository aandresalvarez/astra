import AppKit
import SwiftUI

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
                    .foregroundStyle(Stanford.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !items.isEmpty {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(Stanford.ui(9, weight: .semibold))
                        .foregroundStyle(Stanford.textTertiary)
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
