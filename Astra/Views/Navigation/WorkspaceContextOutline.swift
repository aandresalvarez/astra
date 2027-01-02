import SwiftUI

/// The headings of the instructions and the one on screen.
@MainActor
@Observable
final class WorkspaceContextOutline {
    struct Item: Equatable {
        let title: String
        let level: Int
    }

    enum Place: Hashable {
        case instructions
        case heading(Int)
        case facts
    }

    private(set) var items: [Item] = []
    private(set) var current: Place = .instructions
    /// Where each heading starts. Every key moves them, so no view follows them.
    @ObservationIgnored private(set) var locations: [Int] = []

    init(headings: [WorkspaceContextMarkdown.Heading] = []) {
        update(headings)
    }

    func update(_ headings: [WorkspaceContextMarkdown.Heading]) {
        locations = headings.map(\.location)
        let newItems = headings.map { Item(title: $0.title, level: $0.level) }
        if newItems != items { items = newItems }
    }

    func show(_ place: Place) {
        if place != current { current = place }
    }

    /// The part of the instructions a character belongs to.
    func place(at character: Int) -> Place {
        guard let index = locations.lastIndex(where: { $0 <= character }) else { return .instructions }
        return .heading(index)
    }

    /// How far a row is indented. A text whose top heading is a level 2 starts
    /// at the edge too.
    static func depth(of item: Item, in items: [Item]) -> Int {
        let top = items.map(\.level).min() ?? 1
        return min(item.level - top, 3)
    }
}

/// The left column of the Context page.
struct WorkspaceContextOutlineView: View {
    let outline: WorkspaceContextOutline
    let factCount: Int
    let go: (WorkspaceContextOutline.Place) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    row("Instructions", place: .instructions, isTitle: true)
                    ForEach(Array(outline.items.enumerated()), id: \.offset) { index, item in
                        row(
                            item.title, place: .heading(index),
                            indent: CGFloat(WorkspaceContextOutline.depth(of: item, in: outline.items)) * 14
                        )
                    }
                }
                .padding(12)
            }
            Divider()
            row("Remembered facts", place: .facts, isTitle: true, count: factCount)
                .padding(.horizontal, 12)
                .frame(height: 48)
        }
        .background(Stanford.workspaceContent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Outline")
    }

    private func row(
        _ title: String,
        place: WorkspaceContextOutline.Place,
        indent: CGFloat = 0,
        isTitle: Bool = false,
        count: Int? = nil
    ) -> some View {
        let isCurrent = outline.current == place
        return Button {
            go(place)
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(Stanford.ui(13, weight: isTitle || isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Stanford.workspaceAccent : Stanford.black)
                    .lineLimit(1)
                if let count, count > 0 {
                    Text("\(count)")
                        .font(Stanford.ui(12))
                        .monospacedDigit()
                        .foregroundStyle(Stanford.textSecondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 8 + indent)
            .padding(.trailing, 8)
            .frame(height: 28)
            .background(
                isCurrent ? Stanford.selectionFill : .clear,
                in: RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Go to \(title)")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
