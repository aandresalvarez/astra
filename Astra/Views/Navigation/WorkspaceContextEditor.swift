import AppKit

/// Runs the text view of the Context page: what is typed goes to the draft,
/// the changed lines get their look, and the outline follows. SwiftUI owns the
/// layout around it and never writes the text.
@MainActor
final class WorkspaceContextEditor: NSObject {
    /// Below this much text a slice of restyling fits in one frame.
    private static let fenceSlice = 6_000
    private static let outlineDelay: TimeInterval = 0.2
    /// Room kept around a heading or the cursor when the page scrolls to it.
    private static let scrollMargin: CGFloat = 20
    private static let findBarMargin: CGFloat = 44

    private static let undoNotifications = [
        Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange
    ]

    let draft: WorkspaceContextDraft
    let outline: WorkspaceContextOutline
    /// Drives the toolbar's buttons.
    let formatting = WorkspaceInstructionEditorController()

    private(set) weak var textView: WorkspaceContextTextView?
    private(set) var highlighter: WorkspaceContextHighlighter?
    /// The page's own history. In the window's, an old step could later cut
    /// characters out of a text that was replaced.
    let undoManager = UndoManager()

    /// The text can then be selected, copied and searched, and nothing else.
    private let isReadOnly: Bool
    private var wantsFocus: Bool
    private var isReplacingText = false
    private var isSettling = false
    private var isStylingFences = false
    private var measuredHeight: CGFloat = 0
    private var revealsCursorAfterResize = false
    private var outlineRefresh: DispatchWorkItem?
    private var scrollObservation: NSObjectProtocol?
    /// The scroll position a click in the outline led to. The last headings
    /// cannot reach the top, so until the page moves again the outline keeps
    /// the mark on what was clicked.
    private var chosenScrollPosition: CGFloat?

    init(draft: WorkspaceContextDraft, startsWithCursor: Bool = false, isReadOnly: Bool = false) {
        self.draft = draft
        self.isReadOnly = isReadOnly
        // An empty page waits for text; a written one waits to be read.
        wantsFocus = !isReadOnly && (startsWithCursor || draft.isEmpty)
        // Before the first layout: the outline takes width from the text.
        outline = WorkspaceContextOutline(headings: draft.headings)
        super.init()
    }

    // MARK: - Text view

    func makeTextView() -> WorkspaceContextTextView {
        if let textView { close(textView) }
        // The view is set up while it is empty. With its text in place, some of
        // the settings lay all of it out.
        let storage = NSTextStorage()
        let view = WorkspaceContextTextView.make(storage: storage)
        let highlighter = WorkspaceContextHighlighter(storage: storage, style: WorkspaceContextTextStyle())
        storage.mutableString.setString(draft.text)
        highlighter.styleAll(activeLines: nil)
        view.typingAttributes = highlighter.style.base
        view.isEditable = !isReadOnly
        view.editor = self
        view.delegate = self
        storage.delegate = self
        self.highlighter = highlighter
        textView = view
        formatting.textView = view
        view.setSelectedRange(NSRange(location: 0, length: 0))
        draft.attach(self)
        // AppKit may change the text on undo and redo without a
        // `textDidChange`, and Save would then write what was undone.
        for name in Self.undoNotifications {
            NotificationCenter.default.addObserver(
                self, selector: #selector(undoManagerDidChangeText), name: name, object: undoManager
            )
        }
        return view
    }

    func close(_ view: WorkspaceContextTextView) {
        guard view === textView else { return }
        commitComposition()
        outlineRefresh?.cancel()
        if let scrollObservation { NotificationCenter.default.removeObserver(scrollObservation) }
        scrollObservation = nil
        // By name: AppKit registers a text view's delegate here too, so
        // removing everything would also end `textDidChange`.
        for name in Self.undoNotifications {
            NotificationCenter.default.removeObserver(self, name: name, object: undoManager)
        }
        undoManager.removeAllActions()
        draft.detach(self)
        view.delegate = nil
        view.textStorage?.delegate = nil
        view.editor = nil
        textView = nil
        highlighter = nil
    }

    func textViewMovedToWindow() {
        if let scrollObservation { NotificationCenter.default.removeObserver(scrollObservation) }
        scrollObservation = nil
        guard let textView, let window = textView.window else { return }
        if let clip = textView.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            scrollObservation = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.pageScrolled() }
            }
        }
        guard wantsFocus else { return }
        wantsFocus = false
        DispatchQueue.main.async { [weak textView, weak window] in
            guard let textView, textView.window === window, !textView.isCovered else { return }
            window?.makeFirstResponder(textView)
        }
    }

    // MARK: - Settling

    /// Brings everything that follows from the text up to date: the draft, the
    /// marks, the outline and the height. Every way the text or the cursor can
    /// change ends here, and a second call finds nothing to do.
    func settle() {
        guard let textView, let highlighter, !isReplacingText, !isSettling else { return }
        // Styling the letters an input method is still composing would end the
        // composition: no accents and no Japanese.
        guard !textView.hasMarkedText() else { return updateHeight() }
        guard !textView.isTrackingMouse || highlighter.hasPendingEdit else { return }
        isSettling = true
        defer { isSettling = false }

        let wasEdited = highlighter.hasPendingEdit
        highlighter.settle(activeLines: activeLines)
        if wasEdited {
            draft.edit(currentText, in: self)
            scheduleOutlineRefresh()
        }
        styleFencesLater()
        updateHeight()
    }

    /// Ends what an input method is composing and keeps it, as a click
    /// somewhere else does.
    func commitComposition() {
        guard let textView else { return }
        if textView.hasMarkedText() {
            textView.unmarkText()
            textView.inputContext?.discardMarkedText()
        }
        settle()
    }

    private var currentText: String {
        var text = textView?.string ?? ""
        // The string of a text storage is a bridged one, slow to compare.
        text.makeContiguousUTF8()
        return text
    }

    /// The lines that show their marks. A long selection is there to be copied
    /// or deleted; showing its marks would only make the text jump.
    /// Neither are they of use to someone who cannot write.
    private var activeLines: NSRange? {
        guard !isReadOnly, let textView, textView.window?.firstResponder === textView else { return nil }
        let selection = textView.selectedRange()
        let lines = (textView.string as NSString).lineRange(for: selection)
        return selection.length == 0 || lines.length <= 2_000 ? lines : nil
    }

    private func styleFencesLater() {
        guard highlighter?.hasUnsettledFences == true, !isStylingFences else { return }
        isStylingFences = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isStylingFences = false
            // An edit that is not settled yet settles first and comes back.
            guard let highlighter, let textView, !highlighter.hasPendingEdit, !textView.hasMarkedText() else { return }
            isSettling = true
            highlighter.settleFences(limit: Self.fenceSlice)
            isSettling = false
            if highlighter.hasUnsettledFences {
                styleFencesLater()
            } else {
                updateHeight()
            }
        }
    }

    // MARK: - Height

    func measureHeight(forWidth width: CGFloat) -> CGFloat {
        guard let textView, let container = textView.textContainer, let layoutManager = textView.layoutManager else {
            return 0
        }
        setTextWidth(width)
        layoutManager.ensureLayout(for: container)
        measuredHeight = ceil(layoutManager.usedRect(for: container).height)
        return measuredHeight
    }

    private func setTextWidth(_ width: CGFloat) {
        guard let container = textView?.textContainer, width > 0, abs(container.size.width - width) > 0.5 else { return }
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
    }

    private func updateHeight() {
        guard let textView, let container = textView.textContainer, let layoutManager = textView.layoutManager else {
            return
        }
        layoutManager.ensureLayout(for: container)
        guard abs(ceil(layoutManager.usedRect(for: container).height) - measuredHeight) > 0.5 else { return }
        // The scroll view learns the new height in its next layout pass, and
        // the cursor may be on a line that is not there yet.
        revealsCursorAfterResize = textView.window?.firstResponder === textView
        textView.invalidateIntrinsicContentSize()
    }

    func textViewWasResized() {
        guard let textView else { return }
        // SwiftUI may have asked about another width in between.
        setTextWidth(textView.bounds.width)
        guard revealsCursorAfterResize else { return }
        revealsCursorAfterResize = false
        // The document view gets its own new height after its subviews.
        DispatchQueue.main.async { [weak self] in self?.revealCursor() }
    }

    private func revealCursor() {
        guard let textView, textView.window?.firstResponder === textView else { return }
        let selection = textView.selectedRange()
        if selection.length == 0 { keepRoom(around: selection) }
    }

    /// Scrolls until the range has some room above and below.
    func keepRoom(around range: NSRange) {
        guard let textView, let first = lineRect(at: range.location),
              let last = range.length == 0 ? first : lineRect(at: NSMaxRange(range) - 1) else { return }
        let isFinding = textView.enclosingScrollView?.isFindBarVisible == true
        let area = first.union(last).insetBy(dx: 0, dy: -(isFinding ? Self.findBarMargin : Self.scrollMargin))
        guard area.height < (textView.enclosingScrollView?.contentSize.height ?? 0) else { return }
        textView.scrollToVisible(area)
    }

    // MARK: - Outline

    private func scheduleOutlineRefresh() {
        outlineRefresh?.cancel()
        let refresh = DispatchWorkItem { [weak self] in self?.refreshOutline() }
        outlineRefresh = refresh
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.outlineDelay, execute: refresh)
    }

    func refreshOutline() {
        outlineRefresh?.cancel()
        outlineRefresh = nil
        outline.update(draft.headings)
        pageScrolled()
    }

    /// Scrolls to a heading and puts the cursor there. It does not take the
    /// keyboard: someone who only reads sees no marks.
    func go(to place: WorkspaceContextOutline.Place) {
        guard let textView, let scrollView = textView.enclosingScrollView,
              let document = scrollView.documentView else { return }
        if outlineRefresh != nil { refreshOutline() }
        let target: CGFloat
        switch place {
        case .instructions:
            target = 0
        case .facts:
            target = document.convert(textView.bounds, from: textView).maxY
        case .heading(let index):
            guard outline.locations.indices.contains(index), let rect = lineRect(at: outline.locations[index]) else { return }
            let line = (textView.string as NSString).lineRange(for: NSRange(location: outline.locations[index], length: 0))
            let end = line.location + line.length - (NSMaxRange(line) < (textView.string as NSString).length ? 1 : 0)
            textView.setSelectedRange(NSRange(location: end, length: 0))
            target = document.convert(rect, from: textView).minY - Self.scrollMargin
        }
        let clip = scrollView.contentView
        let lowest = max(0, document.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(0, target), lowest)))
        scrollView.reflectScrolledClipView(clip)
        chosenScrollPosition = clip.bounds.minY
        outline.show(place)
    }

    private func lineRect(at character: Int) -> NSRect? {
        guard let container = textView?.textContainer,
              let layoutManager = textView?.layoutManager as? WorkspaceContextLayoutManager else { return nil }
        layoutManager.ensureLayout(for: container)
        return layoutManager.lineRect(forCharacterAt: character)
    }

    private func pageScrolled() {
        guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer,
              let scrollView = textView.enclosingScrollView, let document = scrollView.documentView else { return }
        let visible = scrollView.contentView.bounds
        if let chosenScrollPosition, abs(chosenScrollPosition - visible.minY) < 1 { return }
        chosenScrollPosition = nil

        let text = document.convert(textView.bounds, from: textView)
        let readingLine = visible.minY + Self.scrollMargin * 2
        let isAtEnd = visible.minY > 0 && visible.maxY >= document.frame.height - 1
        if readingLine < text.minY {
            outline.show(.instructions)
        } else if readingLine >= text.maxY || (isAtEnd && text.maxY < visible.midY) {
            outline.show(.facts)
        } else {
            let point = NSPoint(x: 0, y: readingLine - text.minY)
            let glyph = layoutManager.glyphIndex(for: point, in: container)
            outline.show(outline.place(at: layoutManager.characterIndexForGlyph(at: glyph)))
        }
    }
}

// MARK: - The draft changed somewhere else

extension WorkspaceContextEditor: WorkspaceContextDraftEditor {
    func draftTextWasReplaced() {
        guard let textView, let highlighter else { return }
        isReplacingText = true
        if textView.hasMarkedText() { textView.unmarkText() }
        // A step from before would cut characters out of the new text.
        undoManager.removeAllActions()
        let selection = textView.selectedRange()
        textView.string = draft.text
        undoManager.removeAllActions()
        let length = (draft.text as NSString).length
        textView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
        isReplacingText = false
        highlighter.styleAll(activeLines: activeLines)
        refreshOutline()
        updateHeight()
    }
}

// MARK: - AppKit

extension WorkspaceContextEditor: NSTextViewDelegate, NSTextStorageDelegate {
    func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

    func textDidChange(_ notification: Notification) { settle() }

    func textViewDidChangeSelection(_ notification: Notification) {
        // In the middle of an edit the selection moves before the text view
        // says that it changed. That call follows.
        guard highlighter?.hasPendingEdit == false else { return }
        settle()
    }

    /// Typed text starts plain. It would otherwise take over a mark that is
    /// hidden, or the code face of the word before it.
    func textView(
        _ textView: NSTextView,
        shouldChangeTypingAttributes oldTypingAttributes: [String: Any],
        toAttributes newTypingAttributes: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any] {
        highlighter?.style.base ?? newTypingAttributes
    }

    /// Escape puts the cursor away. It never discards text.
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        textView.window?.makeFirstResponder(nil)
        return true
    }

    @objc private func undoManagerDidChangeText(_ notification: Notification) { settle() }

    /// Before AppKit fixes the attributes: after that, the range is the whole
    /// paragraph with its line break, and a key would style the next line too.
    nonisolated func textStorage(
        _ textStorage: NSTextStorage,
        willProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            guard !isReplacingText else { return }
            highlighter?.noteEdit(in: editedRange, changeInLength: delta)
            // The calls above come for every edit AppKit announces. This one
            // is for those it does not.
            DispatchQueue.main.async { [weak self] in self?.settle() }
        }
    }
}
