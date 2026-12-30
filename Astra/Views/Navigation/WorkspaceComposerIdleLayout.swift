import SwiftUI
import ASTRAModels

/// What the new-task panel shows while it has no conversation yet. Once there
/// is a conversation or a plan, the panel shows that and nothing from here.
enum ChatPanelIdleLayout {
    /// The mark and a prompt in the middle of the screen.
    case hero
    /// A page of a workspace. Its content sits above the composer, below it, or
    /// both; whichever part can grow takes the free height.
    ///
    /// The composer never moves into the page's own scroll view: it keeps one
    /// place in the panel, so a page change or the first message does not
    /// rebuild its field and lose the caret.
    case page(above: AnyView, below: AnyView? = nil)

    var isHero: Bool {
        if case .hero = self { return true }
        return false
    }

    var above: AnyView? {
        if case .page(let above, _) = self { return above }
        return nil
    }

    var below: AnyView? {
        if case .page(_, let below) = self { return below }
        return nil
    }

    /// The field's placeholder. On a page it names the workspace, because
    /// nothing else in the composer says where the task will start.
    func prompt(for workspace: Workspace?) -> Text? {
        guard !isHero, let workspace else { return nil }
        return Text(verbatim: "New task in \(workspace.name)…")
    }

    /// A page is not a new-task screen, so the window keeps the workspace's name.
    func windowTitle(for workspace: Workspace?, isDraft: Bool) -> String {
        guard isHero else { return workspace?.name ?? "ASTRA" }
        return isDraft ? "Draft" : "New Task"
    }

    func windowSubtitle(for workspace: Workspace?) -> String {
        isHero ? workspace?.name ?? "Astra" : ""
    }
}

enum WorkspaceComposerLayout {
    /// The composer's own margin, which `ChatPanelView` puts around its card.
    static let composerInset: CGFloat = 22
    static let composerVerticalInset: CGFloat = 14
    /// What is left to add so that the card lines up with the page's column.
    static let horizontalInset = WorkspacePageLayout.horizontalPadding - composerInset
    static let maximumWidth = WorkspacePageLayout.columnWidth + composerInset * 2
}

extension View {
    /// Lines the composer up with the page around it, and lifts it over the
    /// content below so that its command menu can open downwards. With no page
    /// every value is neutral and the composer is as wide as the panel.
    func composerColumn(onPage: Bool) -> some View {
        frame(maxWidth: onPage ? WorkspaceComposerLayout.maximumWidth : nil)
            .padding(.horizontal, onPage ? WorkspaceComposerLayout.horizontalInset : 0)
            .zIndex(onPage ? 1 : 0)
    }
}
