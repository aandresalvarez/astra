import SwiftUI

/// The look of the window: one green frame around one
/// sheet of content. The bar, the row at the top and a thin edge are the frame.
/// What is selected in it has the color of the sheet and is joined to it.
enum WorkspaceFrameLayout {
    /// The space that a split view keeps between the bar and the sheet.
    static let divider: CGFloat = 1
    /// The green edge at the right side of the sheet and under it.
    static let edge: CGFloat = 6
    static let cornerRadius: CGFloat = 12
    /// The inner curve where a selected row or tab meets the sheet.
    static let jointRadius: CGFloat = 10
    /// The green over a tab of the shelf.
    static let tabTopInset: CGFloat = 7
}

extension View {
    /// The row at the top of the window: green, with content that reads on it.
    func workspaceFrameRow() -> some View { modifier(WorkspaceFrameRow()) }

    /// For what opens over the content from inside the frame, which is dark.
    func workspaceContentScheme() -> some View { modifier(WorkspaceContentScheme()) }

    /// The green edge and the round corners around the sheet. They are drawn
    /// over it: a clip would also cut a web page and what a page opens.
    func workspaceSheetFrame() -> some View {
        padding(.trailing, WorkspaceFrameLayout.edge)
            .padding(.bottom, WorkspaceFrameLayout.edge)
            .overlay(alignment: .leading) {
                // Over the divider of the split view, which would leave a line
                // of green between the selected row and the sheet.
                Stanford.workspaceContent
                    .frame(width: WorkspaceFrameLayout.divider)
                    .offset(x: -WorkspaceFrameLayout.divider)
                    .padding(.top, WorkspacePageLayout.headerHeight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay {
                WorkspaceSheetCorners()
                    .fill(Stanford.workspaceBarBackground, style: FillStyle(eoFill: true))
                    .padding(.top, WorkspacePageLayout.headerHeight)
                    .padding(.leading, -WorkspaceFrameLayout.divider)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .background(Stanford.workspaceBarBackground, ignoresSafeAreaEdges: .all)
            .ignoresSafeArea(.container, edges: .top)
            .tint(Stanford.workspaceAccent)
    }
}

private struct WorkspaceFrameRow: ViewModifier {
    @Environment(\.colorScheme) private var contentScheme

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, .dark)
            .environment(\.workspaceBarContentScheme, contentScheme)
            .background(Stanford.workspaceBarBackground, ignoresSafeAreaEdges: .top)
    }
}

private struct WorkspaceContentScheme: ViewModifier {
    @Environment(\.workspaceBarContentScheme) private var contentScheme

    func body(content: Content) -> some View {
        content.environment(\.colorScheme, contentScheme)
    }
}

/// Everything but the sheet: the edge and the corners. Fill it even-odd.
struct WorkspaceSheetCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let edge = WorkspaceFrameLayout.edge
        let sheet = CGRect(
            x: rect.minX, y: rect.minY, width: max(0, rect.width - edge), height: max(0, rect.height - edge)
        )
        var path = Path(rect)
        path.addRoundedRect(
            in: sheet,
            cornerSize: CGSize(width: WorkspaceFrameLayout.cornerRadius, height: WorkspaceFrameLayout.cornerRadius)
        )
        return path
    }
}

/// A selected row of the bar: round at the left side, and at the right side an
/// inner curve above and below that leads into the sheet. The curves are
/// outside its frame.
struct WorkspaceJoinedRowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = min(Stanford.radiusMedium, rect.height / 2)
        let joint = WorkspaceFrameLayout.jointRadius
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY - joint))
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
            tangent2End: CGPoint(x: rect.maxX - joint, y: rect.minY), radius: joint
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.minY),
            tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: radius
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
            tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: radius
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
            tangent2End: CGPoint(x: rect.maxX, y: rect.maxY + joint), radius: joint
        )
        path.closeSubpath()
        return path
    }
}

/// The selected tab of the shelf: round at the top, and with an inner curve at
/// each foot, outside its frame, that leads into the shelf.
struct WorkspaceJoinedTabShape: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = min(WorkspaceFrameLayout.cornerRadius, rect.height / 2)
        let joint = min(WorkspaceFrameLayout.jointRadius, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX - joint, y: rect.maxY))
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
            tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: joint
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.minY),
            tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: radius
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
            tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: radius
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
            tangent2End: CGPoint(x: rect.maxX + joint, y: rect.maxY), radius: joint
        )
        path.closeSubpath()
        return path
    }
}

/// Behind the selected page in the row: a tab of the sheet under it.
struct WorkspaceJoinedPageTab: View {
    var body: some View {
        WorkspaceJoinedTabShape()
            .fill(Stanford.workspaceContent)
            .padding(.top, WorkspaceFrameLayout.tabTopInset)
            .accessibilityHidden(true)
    }
}

/// A short line between groups of buttons in the row.
struct WorkspaceFrameRule: View {
    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.3))
            .frame(width: 1, height: 22)
            .accessibilityHidden(true)
    }
}
