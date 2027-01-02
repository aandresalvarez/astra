import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
@testable import ASTRA

/// The row and the task list in a real window: what a pure rule cannot answer.
@Suite("Workspace header in a window", .serialized)
@MainActor
struct WorkspaceHeaderHostedTests {
    private static let widths: [CGFloat] = [560, 640, 760, 900, 1100, 1320, 1600]
    private static let longName = "A workspace with a very long name that nobody shortened yet"

    @Test("The row keeps its height and its last button inside every window width", arguments: widths)
    func rowFits(width: CGFloat) throws {
        for isTaskOpen in [false, true] {
            let host = NSHostingView(rootView: makeRow(isTaskOpen: isTaskOpen))
            let window = HostedWindow(content: host, size: CGSize(width: width, height: 52))
            defer { window.close() }

            let end = try #require(window.first(HeaderProbe.self) { $0.name == "trailing" })
            let frame = end.convert(end.bounds, to: host)
            #expect(frame.width == HeaderProbe.size.width)
            #expect(frame.maxX <= width - 13, "task open: \(isTaskOpen), ends at \(frame.maxX) of \(width)")
            #expect(frame.minY >= 0 && frame.maxY <= 52)
            let menu = window.first(HeaderProbe.self) { $0.name == "taskMenu" }
            #expect((menu != nil) == isTaskOpen)
        }
    }

    @Test("The menu of the task stands beside its name, and stays the same one when the window gets narrow")
    func taskMenuStaysBesideTheName() throws {
        let host = NSHostingView(rootView: makeRow(isTaskOpen: true, title: "Monthly numbers"))
        let window = HostedWindow(content: host, size: CGSize(width: 1600, height: 52))
        defer { window.close() }
        func frame(_ name: String) throws -> CGRect {
            let view = try #require(window.first(HeaderProbe.self) { $0.name == name })
            return view.convert(view.bounds, to: host)
        }
        let menu = try #require(window.first(HeaderProbe.self) { $0.name == "taskMenu" })
        // A short name, so the rest of a wide row is free.
        #expect(try frame("taskMenu").maxX < 900)
        #expect(try frame("taskControls").minX > 1400)
        let wide = try frame("taskMenu").minX

        // Each width can take another step of the row, and the menu can be open.
        for width in Self.widths.reversed() {
            window.window.setContentSize(CGSize(width: width, height: 52))
            window.settle()
            #expect(window.first(HeaderProbe.self) { $0.name == "taskMenu" } === menu, "at \(width)")
            #expect(try frame("taskMenu").maxX < frame("taskControls").minX, "at \(width)")
        }
        #expect(try frame("taskMenu").minX < wide)
    }

    @Test("With the page of a routine the row fits every window width too", arguments: widths)
    func routineRowFits(width: CGFloat) throws {
        let title = String(repeating: "A long name of a routine ", count: 8)
        for runNow in [WorkspaceHeaderRoutine.RunNow.ready, .running, nil] {
            let routine = WorkspaceHeaderRoutine(id: UUID(), title: title, runNow: runNow)
            let host = NSHostingView(rootView: makeRow(isTaskOpen: false, routine: routine))
            let window = HostedWindow(content: host, size: CGSize(width: width, height: 52))
            defer { window.close() }
            let end = try #require(window.first(HeaderProbe.self) { $0.name == "trailing" })
            let frame = end.convert(end.bounds, to: host)
            #expect(frame.width == HeaderProbe.size.width)
            #expect(frame.maxX <= width - 13, "\(String(describing: runNow)) ends at \(frame.maxX) of \(width)")
            #expect(frame.minY >= 0 && frame.maxY <= 52)
        }
    }

    @Test("The count of a page is a circle, and gets wider with its digits")
    func countShape() {
        func size(_ count: Int) -> CGSize { NSHostingView(rootView: WorkspaceHeaderCount(count: count)).fittingSize }
        #expect(size(1).width == size(1).height)
        #expect(size(9) == size(1), "Another digit does not move the tabs")
        #expect(size(1_234).width > size(1).width)
        #expect(size(1_234).height == size(1).height)
    }

    @Test("In the task list, typing searches, arrows move, Return opens and Escape closes")
    func taskListKeyboard() throws {
        let tasks = [("Report one", 3), ("Report two", 2), ("Notes", 1)].map { title, minute in
            let task = AgentTask(title: title, goal: title)
            task.status = .completed
            task.updatedAt = Date(timeIntervalSince1970: TimeInterval(minute * 60))
            return task
        }
        var opened: [PersistentIdentifier] = []
        var closes = 0
        let picker = WorkspaceTaskPicker(
            workspaceName: "Sample data",
            initialState: WorkspaceTaskPickerState(
                entries: WorkspaceTaskPickerEntry.entries(from: tasks), openTaskID: tasks[2].persistentModelID
            ),
            onOpenTask: { opened.append($0) },
            onShowBoard: {},
            onClose: { closes += 1 }
        )
        let window = HostedWindow(content: NSHostingView(rootView: picker), size: CGSize(width: 440, height: 420))
        defer { window.close() }

        let field = try #require(window.first(NSTextField.self) { $0.isEditable })
        // A window that is not key does not always follow a focus state.
        func takeKeyboard() {
            if field.currentEditor() == nil { window.window.makeFirstResponder(field) }
            window.settle { field.currentEditor() != nil }
        }
        takeKeyboard()

        // Return without typing stays on the open task.
        try window.press(.enter)
        window.settle { opened.count == 1 }
        #expect(opened.last == tasks[2].persistentModelID)

        takeKeyboard()
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("report", replacementRange: NSRange(location: NSNotFound, length: 0))
        window.settle()
        try window.press(.down)
        window.settle()
        try window.press(.enter)
        window.settle { opened.count == 2 }
        #expect(opened.last == tasks[1].persistentModelID)

        try window.press(.escape)
        window.settle { closes == 1 }
        #expect(closes == 1)
    }

    private final class Held {}

    @Test("A row that left the window lets go of its actions")
    func rowIsReleased() {
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        let window = HostedWindow(content: host, size: CGSize(width: 900, height: 52))
        defer { window.close() }
        func isShown() -> Bool { window.first(HeaderProbe.self) { $0.name == "trailing" } != nil }

        weak var held: Held?
        autoreleasepool {
            let owner = Held()
            held = owner
            host.rootView = AnyView(WorkspaceHeaderRow(
                model: WorkspaceHeaderModel(workspaceID: UUID(), workspaceName: "Sample data"),
                actions: WorkspaceHeaderActions(openSection: { _ in }, newTask: { withExtendedLifetime(owner) {} }),
                taskMenu: { _ in EmptyView() },
                taskControls: { EmptyView() },
                trailing: { HeaderProbeView(name: "trailing") }
            ))
            window.settle { isShown() }
        }
        #expect(isShown())
        autoreleasepool {
            host.rootView = AnyView(EmptyView())
            window.settle { held == nil }
        }
        #expect(held == nil)
    }

    private func makeRow(
        isTaskOpen: Bool, title: String = String(repeating: "A long task title ", count: 12),
        routine: WorkspaceHeaderRoutine? = nil
    ) -> some View {
        var model = WorkspaceHeaderModel(workspaceID: UUID(), workspaceName: Self.longName)
        model.sections = WorkspaceSection.visible(hasApps: true)
        model.selectedSection = .capabilities
        model.counts = [.tasks: 1_234, .apps: 12, .capabilities: 48, .routines: 16]
        if isTaskOpen {
            let task = AgentTask(title: title, goal: "Goal")
            task.status = .completed
            model.openTask = WorkspaceHeaderTask(task: task)
        }
        model.openRoutine = routine
        var actions = WorkspaceHeaderActions(openSection: { _ in }, newTask: {})
        actions.renameWorkspace = {}
        actions.archiveWorkspace = {}
        actions.toggleDetails = {}
        actions.runRoutine = {}
        return WorkspaceHeaderRow(
            model: model,
            actions: actions,
            taskMenu: { _ in HeaderProbeView(name: "taskMenu") },
            taskControls: { HeaderProbeView(name: "taskControls") },
            trailing: { HeaderProbeView(name: "trailing") }
        )
    }
}

/// Stands for a button in one of the row's slots, and tells where it landed.
private final class HeaderProbe: NSView {
    static let size = CGSize(width: 60, height: 28)
    var name = ""
}

private struct HeaderProbeView: View {
    let name: String

    var body: some View {
        Representable(name: name).frame(width: HeaderProbe.size.width, height: HeaderProbe.size.height)
    }

    private struct Representable: NSViewRepresentable {
        let name: String

        func makeNSView(context: Context) -> HeaderProbe {
            let view = HeaderProbe()
            view.name = name
            return view
        }

        func updateNSView(_ view: HeaderProbe, context: Context) {
            view.name = name
        }
    }
}

/// A window off every display that never becomes key: events reach it only
/// through `sendEvent`, so nothing here touches the user's own windows.
@MainActor
private final class HostedWindow {
    enum Key {
        case enter, down, escape

        var code: UInt16 {
            switch self {
            case .enter: 36
            case .down: 125
            case .escape: 53
            }
        }

        var characters: String {
            switch self {
            case .enter: "\r"
            case .down: "\u{F701}"
            case .escape: "\u{1b}"
            }
        }
    }

    let window: NSWindow
    private let content: NSView

    init(content: NSView, size: CGSize) {
        self.content = content
        window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        content.frame = NSRect(origin: .zero, size: size)
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        window.displayIfNeeded()
        settle()
    }

    func press(_ key: Key) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: key == .down ? [.numericPad, .function] : [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: key.characters, charactersIgnoringModifiers: key.characters,
            isARepeat: false, keyCode: key.code
        ))
        window.sendEvent(event)
    }

    /// Turns the run loop until `done`, counting turns and not seconds.
    func settle(until done: () -> Bool = { false }) {
        for _ in 0..<60 {
            if done() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
    }

    func first<Found: NSView>(_ type: Found.Type, where matches: (Found) -> Bool) -> Found? {
        Self.first(type, in: content, where: matches)
    }

    func close() {
        window.makeFirstResponder(nil)
        window.contentView = nil
        window.close()
    }

    private static func first<Found: NSView>(
        _ type: Found.Type, in view: NSView, where matches: (Found) -> Bool
    ) -> Found? {
        if let found = view as? Found, matches(found) { return found }
        for subview in view.subviews {
            if let found = first(type, in: subview, where: matches) { return found }
        }
        return nil
    }
}
