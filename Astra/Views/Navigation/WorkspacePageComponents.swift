import SwiftUI

/// One centered column. Every page of a workspace uses it, except Tasks and
/// Context, which take the whole width.
///
/// The containers of a page keep what is in them, and no closure: SwiftUI would
/// run that one again without the page around it, which asks first whether its
/// model is still there. Reading a removed model ends the app.
struct WorkspacePage<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WorkspacePageLayout.blockSpacing) { content }
                .frame(maxWidth: WorkspacePageLayout.columnWidth, alignment: .leading)
                .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
                .padding(.vertical, WorkspacePageLayout.verticalPadding)
                .frame(maxWidth: .infinity)
        }
    }
}

/// The first line of a page: what it is for, and the one thing it can add.
struct WorkspacePageHeader<Action: View>: View {
    private let title: String
    private let detail: String
    private let action: Action

    init(title: String, detail: String = "", @ViewBuilder action: () -> Action) {
        self.title = title
        self.detail = detail
        self.action = action()
    }

    /// Beside a shelf a page can be too narrow for both, and the title would
    /// then break in the middle of a word.
    private static var minimumTextWidth: CGFloat { 220 }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                text.frame(
                    minWidth: Self.minimumTextWidth, idealWidth: Self.minimumTextWidth,
                    maxWidth: .infinity, alignment: .leading
                )
                action
            }
            VStack(alignment: .leading, spacing: 10) {
                text.frame(maxWidth: .infinity, alignment: .leading)
                action
            }
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Stanford.pageTitle(24)).foregroundStyle(Stanford.black)
            if !detail.isEmpty {
                Text(detail).font(Stanford.ui(15)).foregroundStyle(Stanford.textSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The one card boundary of a list or a text on a page.
struct WorkspacePageCard<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 16)
            .pageCardSurface()
    }
}

extension View {
    /// The surface of that card, for content with its own margins.
    func pageCardSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
        return frame(maxWidth: .infinity, alignment: .leading)
            .background(Stanford.cardBackground, in: shape)
            .overlay { shape.strokeBorder(Stanford.workspaceBorder) }
    }
}

/// A text button that says one verb, on the right of a title.
struct WorkspacePageVerb: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(Stanford.ui(13, weight: .semibold))
            .foregroundStyle(Stanford.workspaceAccent)
    }
}
