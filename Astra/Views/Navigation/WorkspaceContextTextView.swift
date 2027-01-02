import AppKit
import SwiftUI

/// The instructions inside the page's one scroll view. The text view is as tall
/// as its text and never scrolls by itself, so the title above and the facts
/// below move with it.
struct WorkspaceContextTextEditor: NSViewRepresentable {
    let editor: WorkspaceContextEditor
    var minimumHeight: CGFloat = 0

    func makeNSView(context: Context) -> WorkspaceContextTextView {
        editor.makeTextView()
    }

    /// No text to write: the draft tells the editor when it is replaced.
    func updateNSView(_ view: WorkspaceContextTextView, context: Context) {
        view.isCovered = context.environment.isCoveredByShelf
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: WorkspaceContextTextView, context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width > 0, width < 100_000 else { return nil }
        return CGSize(width: width, height: max(minimumHeight, editor.measureHeight(forWidth: width)))
    }

    static func dismantleNSView(_ view: WorkspaceContextTextView, coordinator: ()) {
        view.editor?.close(view)
    }
}

final class WorkspaceContextTextView: NSTextView {
    weak var editor: WorkspaceContextEditor?
    /// The marks appear when the mouse is up. Before that they would move the
    /// text under the pointer.
    private(set) var isTrackingMouse = false
    /// By a shelf that has the whole window. Tab must not come here then, and
    /// change a text that nobody sees.
    var isCovered = false {
        didSet {
            if isCovered, window?.firstResponder === self { window?.makeFirstResponder(nil) }
        }
    }

    override var acceptsFirstResponder: Bool { !isCovered && super.acceptsFirstResponder }

    static func make(storage: NSTextStorage) -> WorkspaceContextTextView {
        let layoutManager = WorkspaceContextLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        // The editor sets the width. A container that follows the view would
        // lay out the whole text once at the width of a view with no size yet.
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)

        let view = WorkspaceContextTextView(frame: .zero, textContainer: container)
        view.selectedTextAttributes = Stanford.textSelectionAttributes
        view.isRichText = false
        view.importsGraphics = false
        view.isEditable = true
        view.isSelectable = true
        view.allowsUndo = true
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = .zero
        // SwiftUI gives it the height that `measureHeight` asks for.
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.insertionPointColor = .labelColor
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.setAccessibilityLabel("Workspace instructions")
        view.setAccessibilityIdentifier("WorkspaceContextInstructions")
        return view
    }

    override func mouseDown(with event: NSEvent) {
        isTrackingMouse = true
        super.mouseDown(with: event)
        isTrackingMouse = false
        editor?.settle()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        settleAfterFocusChange()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        settleAfterFocusChange()
        return accepted
    }

    /// The window names its new first responder only after both calls return.
    private func settleAfterFocusChange() {
        DispatchQueue.main.async { [weak self] in self?.editor?.settle() }
    }

    /// Typing and the find bar bring a place into view this way. AppKit stops
    /// at its edge, which the find bar covers.
    override func scrollRangeToVisible(_ range: NSRange) {
        super.scrollRangeToVisible(range)
        editor?.keepRoom(around: range)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        editor?.textViewMovedToWindow()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        editor?.textViewWasResized()
    }
}
