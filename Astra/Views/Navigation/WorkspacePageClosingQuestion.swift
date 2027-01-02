import AppKit
import SwiftData
import SwiftUI

/// Where the tab is that ASTRA asks about.
struct WorkspaceShelfClosingSpot: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }

    static let width: CGFloat = 320
    private static let margin: CGFloat = 8

    /// Under the tab, inside the shelf.
    static func origin(under tab: CGRect, shelfWidth: CGFloat) -> CGPoint {
        CGPoint(x: max(margin, min(tab.minX, shelfWidth - width - margin)), y: tab.maxY + 6)
    }
}

/// ASTRA asks before a page closes that a task works in or waits at. A click
/// outside, Esc and Return keep the page.
struct WorkspacePageClosingQuestion: View {
    let page: ShelfBrowserSession
    let openTask: ShelfBrowserOwner?
    let tab: CGRect
    let shelfWidth: CGFloat
    let closePage: () -> Void
    let keepOpen: () -> Void

    @Environment(\.modelContext) private var modelContext

    var body: some View {
        let use = WorkspacePageUse(of: page, openTask: openTask, in: modelContext)
        let origin = WorkspaceShelfClosingSpot.origin(under: tab, shelfWidth: shelfWidth)
        ZStack(alignment: .topLeading) {
            // The click that keeps the page must not also land in it.
            Button(action: keepOpen) { Color.black.opacity(0.001).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            if let use {
                card(use).offset(x: origin.x, y: origin.y)
            }
        }
        .background { WorkspacePageQuestionKeys(keepOpen: keepOpen) }
        // The task ended or went on without the page: there is nothing to ask.
        .onChange(of: use?.isInUse != true, initial: true) { _, isOver in
            if isOver { keepOpen() }
        }
    }

    private func card(_ use: WorkspacePageUse) -> some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
        let title = TaskPageWords.closingTitle(use.otherTask, isRunning: use.isRunning)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                TaskPageMark(state: use.state, isOwn: use.isOwn, size: 14).frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(Stanford.ui(14, weight: .semibold))
                        .foregroundStyle(Stanford.black)
                        .lineLimit(3)
                    Text(TaskPageWords.closingDetail(isRunning: use.isRunning))
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                CapabilityQuietButton(TaskPageWords.closePage, style: .bordered, action: closePage)
                    .help(TaskPageWords.closeHelp(isRunning: use.isRunning))
                CapabilityPrimaryButton(TaskPageWords.keepOpen, action: keepOpen)
                    .help("Keep the page open (Esc)")
            }
        }
        .padding(14)
        .frame(width: WorkspaceShelfClosingSpot.width, alignment: .leading)
        .background { shape.fill(Stanford.menuBackground).shadow(color: .black.opacity(0.22), radius: 16, y: 6) }
        .overlay { shape.strokeBorder(Stanford.workspaceBorder) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isModal)
    }
}

/// Esc and Return belong to the question while it is there. The web page or the
/// composer has the keyboard at that moment, so it gives it up and gets it back.
/// Put it behind the question, with the size of the shelf.
private struct WorkspacePageQuestionKeys: NSViewRepresentable {
    let keepOpen: () -> Void

    func makeNSView(context: Context) -> WorkspacePageQuestionKeysView { WorkspacePageQuestionKeysView() }
    func updateNSView(_ nsView: WorkspacePageQuestionKeysView, context: Context) { nsView.keepOpen = keepOpen }
    static func dismantleNSView(_ nsView: WorkspacePageQuestionKeysView, coordinator: ()) { nsView.stop() }
}

@MainActor
final class WorkspacePageQuestionKeysView: NSView {
    var keepOpen: (() -> Void)?
    private var monitor: Any?
    private weak var asked: NSWindow?
    private weak var previous: NSResponder?

    private static let escape: UInt16 = 53
    private static let returnKeys: Set<UInt16> = [36, 76]

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        // Not in the middle of an update of the views, which follow the focus.
        DispatchQueue.main.async { [weak self] in self?.takeKeyboard() }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.takes(event) == true ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard let asked else { return }
        self.asked = nil
        DispatchQueue.main.async { [weak asked, weak previous] in
            // Not when the person went somewhere else meanwhile, or the page is gone.
            guard let asked, asked.firstResponder === asked, let view = previous as? NSView, view.window === asked else { return }
            asked.makeFirstResponder(view)
        }
    }

    private func takeKeyboard() {
        guard monitor != nil, let window else { return }
        asked = window
        // The text of a field is edited by a view that the window lends it.
        let responder = window.firstResponder
        let editor = (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0 : nil }
        previous = editor.map { $0.delegate as? NSResponder } ?? responder
        window.makeFirstResponder(nil)
    }

    private func takes(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil else { return false }
        guard event.type == .keyDown else {
            // A click beside the shelf does what it always does, and ends the
            // question. In the shelf the layer around the card takes it.
            if !convert(bounds, to: nil).contains(event.locationInWindow) { keepOpen?() }
            return false
        }
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        // Return belongs to the text that the person went to meanwhile.
        let isForQuestion = event.keyCode == Self.escape
            || (Self.returnKeys.contains(event.keyCode) && window.firstResponder === window)
        if isForQuestion { keepOpen?() }
        return isForQuestion
    }
}
