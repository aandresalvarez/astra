import Combine
import SwiftUI

/// What the composer knows of the pages in the shelf.
@MainActor
struct WorkspacePageContext {
    let store: WorkspacePageStore
    let owner: ShelfFilesOwner
    /// The page that is on screen in the shelf. Nil while the shelf is hidden or
    /// shows something else.
    let shownPage: ShelfBrowserSession?
    /// Opens the shelf at this page.
    let show: (ShelfBrowserSession) -> Void
}

private struct WorkspacePageContextKey: EnvironmentKey {
    static let defaultValue: WorkspacePageContext? = nil
}

extension EnvironmentValues {
    /// Nil where the browser is off, and where a task cannot get a page.
    var workspacePages: WorkspacePageContext? {
        get { self[WorkspacePageContextKey.self] }
        set { self[WorkspacePageContextKey.self] = newValue }
    }
}

extension WorkspacePageContext {
    /// The same pages, with none of them on screen.
    var withoutShownPage: WorkspacePageContext {
        WorkspacePageContext(store: store, owner: owner, shownPage: nil, show: show)
    }
}

/// The pages for everything in the detail area of the window.
struct WorkspacePagesScope: ViewModifier {
    let pages: WorkspacePageContext?
    let didCloseByItself: PassthroughSubject<Void, Never>
    let showNextTab: () -> Void
    let isAskedFor: PassthroughSubject<ShelfFilesOwner, Never>
    let showWorkspace: (ShelfFilesOwner) -> Void

    func body(content: Content) -> some View {
        content
            .environment(\.workspacePages, pages)
            .onReceive(didCloseByItself, perform: showNextTab)
            .onReceive(isAskedFor, perform: showWorkspace)
    }
}

/// In a narrow window Details can have the place of a shelf that is open. Its
/// page is not on screen then, and only the panels know that.
struct WorkspaceShownPageScope: ViewModifier {
    let isShelfShown: Bool
    @Environment(\.workspacePages) private var pages

    func body(content: Content) -> some View {
        content.environment(\.workspacePages, isShelfShown ? pages : pages?.withoutShownPage)
    }
}
