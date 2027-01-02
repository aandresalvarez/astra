import SwiftUI

/// The detail column of a window, with the panels at its right side: Details
/// under the header row, and the shelf beside both.
///
/// The page keeps the whole width of the column here. It learns through
/// `workspaceSidePanelWidths` how much of it is free, because a transcript has to
/// keep a stable width while a panel opens (`WorkspaceSidePanelLayoutMode`).
/// For the same reason no change of a panel is animated.
struct WorkspaceShellPanels<Header: View & Equatable, Content: View, Details: View, Shelf: View>: View {
    /// Without the width, which comes from `shelfWidth`.
    let request: WorkspaceSidePanelRequest
    let isShelfWide: Bool
    @ObservedObject var shelfWidth: WorkspaceShelfWidthStore
    /// Nil where there is no shelf to show, and then no button either.
    let onShowShelf: (() -> Void)?
    /// It gets the panels that are on screen, which can be fewer than the person
    /// asked for.
    let header: (WorkspaceSidePanelWidths) -> Header
    // Built once for each change of the window, and not for each step of a drag.
    private let content: Content
    private let details: Details
    private let shelf: Shelf

    @State private var drag: Drag?

    init(
        request: WorkspaceSidePanelRequest,
        isShelfWide: Bool,
        shelfWidth: WorkspaceShelfWidthStore,
        onShowShelf: (() -> Void)?,
        header: @escaping (WorkspaceSidePanelWidths) -> Header,
        @ViewBuilder content: () -> Content,
        @ViewBuilder details: () -> Details,
        @ViewBuilder shelf: () -> Shelf
    ) {
        self.request = request
        self.isShelfWide = isShelfWide
        self.shelfWidth = shelfWidth
        self.onShowShelf = onShowShelf
        self.header = header
        self.content = content()
        self.details = details()
        self.shelf = shelf()
    }

    private struct Drag: Equatable {
        let start: CGFloat
        var width: CGFloat
    }

    var body: some View {
        GeometryReader { proxy in
            let widths = widths(available: proxy.size.width)
            ZStack(alignment: .topTrailing) {
                WorkspaceShellDetail(
                    header: header(widths), trailing: trailing(widths), headerTrailingInset: widths.shelf
                ) { content }
                .environment(\.workspaceSidePanelWidths, widths)
                .modifier(WorkspaceShownPageScope(isShelfShown: widths.showsShelf))
                .environment(\.isCoveredByShelf, widths.showsShelf && isShelfWide)
                .accessibilityHidden(widths.showsShelf && isShelfWide)
                if widths.showsDetails {
                    // It has a background and an edge of its own.
                    details
                        .frame(width: widths.details)
                        .frame(maxHeight: .infinity)
                        .padding(.top, WorkspacePageLayout.headerHeight)
                        .padding(.trailing, widths.shelf)
                        .accessibilityHidden(widths.showsShelf && isShelfWide)
                }
                if widths.showsShelf {
                    shelfPanel(widths, available: proxy.size.width)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .animation(nil, value: widths)
            .animation(nil, value: isShelfWide)
        }
        .workspaceSheetFrame()
    }

    private func widths(available: CGFloat) -> WorkspaceSidePanelWidths {
        var request = request
        request.shelfWidth = drag?.width ?? shelfWidth.width
        return .resolve(available: available, request: request)
    }

    @ViewBuilder
    private func trailing(_ widths: WorkspaceSidePanelWidths) -> some View {
        if !widths.showsShelf, let onShowShelf {
            WorkspaceShelfToggle(isShown: false, action: onShowShelf)
        }
    }

    private func shelfPanel(_ widths: WorkspaceSidePanelWidths, available: CGFloat) -> some View {
        shelf
            .frame(width: isShelfWide ? available : widths.shelf)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .leading) {
                if !isShelfWide {
                    ZStack(alignment: .leading) {
                        edge(isActive: drag != nil)
                        resizeHandle(widths, available: available)
                    }
                }
            }
    }

    private func edge(isActive: Bool) -> some View {
        Rectangle()
            .fill(isActive ? Stanford.workspaceAccent : Stanford.borderSubtle)
            .frame(width: isActive ? 3 : 1)
            // The shelf and the page share one frame above them.
            .padding(.top, WorkspacePageLayout.headerHeight)
            .allowsHitTesting(false)
    }

    private func resizeHandle(_ shown: WorkspaceSidePanelWidths, available: CGFloat) -> some View {
        ShelfResizeHandle(
            helpText: "Drag to resize the shelf",
            onChanged: { translation in
                let start = drag?.start ?? shown.shelf
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { drag = Drag(start: start, width: start - translation.width) }
            },
            onEnded: {
                // What was on screen, and not where the pointer went.
                if drag != nil { shelfWidth.setWidth(widths(available: available).shelf) }
                drag = nil
            }
        )
    }
}
