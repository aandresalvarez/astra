import AppKit
import SwiftUI
import WebKit

/// Marks where a menu of the right button belongs. It stands behind the content
/// and takes no event: a view over the content would take the clicks that text
/// and other AppKit views below it need.
struct AppMenuPlace: NSViewRepresentable {
    /// Nil where the right button opens nothing.
    let onOpen: ((CGPoint) -> Void)?

    func makeNSView(context: Context) -> AppMenuPlaceView {
        let view = AppMenuPlaceView()
        view.onOpen = onOpen
        return view
    }

    func updateNSView(_ view: AppMenuPlaceView, context: Context) { view.onOpen = onOpen }
}

final class AppMenuPlaceView: NSView {
    var onOpen: ((CGPoint) -> Void)?

    /// The same corner as in SwiftUI.
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { AppMenuRightButton.shared.remove(self) } else { AppMenuRightButton.shared.add(self) }
    }

    /// Where it stands in its window, from the back to the front.
    fileprivate var depth: [Int] {
        var depth: [Int] = []
        var view: NSView = self
        while let parent = view.superview {
            depth.append(parent.subviews.firstIndex(of: view) ?? 0)
            view = parent
        }
        return depth.reversed()
    }
}

/// Listens to the right button, and to a click with Control, for every place.
@MainActor
final class AppMenuRightButton {
    static let shared = AppMenuRightButton()

    private let places = NSHashTable<AppMenuPlaceView>.weakObjects()
    private var monitor: Any?

    func add(_ place: AppMenuPlaceView) {
        places.add(place)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            MainActor.assumeIsolated { AppMenuRightButton.shared.handle(event) ? nil : event }
        }
    }

    func remove(_ place: AppMenuPlaceView) { places.remove(place) }

    /// Opens the menu at the pointer. True when nobody else may have the event.
    func handle(_ event: NSEvent) -> Bool {
        let isControlClick = event.type == .leftMouseDown && event.modifierFlags.contains(.control)
        guard event.type == .rightMouseDown || isControlClick,
              let place = place(at: event), let onOpen = place.onOpen else { return false }
        let point = place.convert(event.locationInWindow, from: nil)
        // After the event: an open menu or a hover card closes on it first.
        DispatchQueue.main.async { onOpen(point) }
        // A button takes a click with Control for a click.
        return isControlClick
    }

    /// The place in front at the pointer. Of two that lie in each other, that
    /// is the inner one.
    func place(at event: NSEvent) -> AppMenuPlaceView? {
        guard let window = event.window, !hasItsOwnMenu(event, in: window) else { return nil }
        return places.allObjects
            .filter { place in
                let point = place.convert(event.locationInWindow, from: nil)
                // `visibleRect` can be larger than the view, and smaller in a scroll view.
                return place.window === window && !place.isHiddenOrHasHiddenAncestor
                    && place.bounds.contains(point) && place.visibleRect.contains(point)
            }
            .max { $0.depth.lexicographicallyPrecedes($1.depth) }
    }

    /// Text that can be selected has the menu of the system, with Copy and
    /// Look Up. So has a web page.
    private func hasItsOwnMenu(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let content = window.contentView, let frame = content.superview else { return false }
        var view = content.hitTest(frame.convert(event.locationInWindow, from: nil))
        while let current = view {
            if current is NSText || current is NSTextField || current is WKWebView { return true }
            view = current.superview
        }
        return false
    }
}
