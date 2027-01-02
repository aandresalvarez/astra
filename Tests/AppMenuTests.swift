import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ASTRA

// One at a time: a menu that opens closes the one before it.
@Suite("App menu", .serialized)
@MainActor
struct AppMenuTests {
    @Test("Arrow keys pass over a row that is off and stop at both ends")
    func arrowKeysSkipWhatIsOff() {
        let rows = [false, true, false].map { AppMenuModel.Row(id: UUID(), isOff: $0) }
        let (first, off, last) = (rows[0].id, rows[1].id, rows[2].id)
        #expect(AppMenuModel.moved(from: first, by: 1, in: rows) == last)
        #expect(AppMenuModel.moved(from: last, by: 1, in: rows) == last)
        #expect(AppMenuModel.moved(from: last, by: -1, in: rows) == first)
        #expect(AppMenuModel.moved(from: first, by: -1, in: rows) == first)
        #expect(AppMenuModel.moved(from: nil, by: 1, in: rows) == first)
        #expect(AppMenuModel.moved(from: nil, by: -1, in: rows) == last)
        #expect(AppMenuModel.moved(from: off, by: 1, in: [rows[1]]) == nil)
    }

    @Test("A key reaches only a row that is on")
    func keysGoToTheSelectedRow() {
        let rows = [true, false].map { AppMenuModel.Row(id: UUID(), isOff: $0) }
        let model = AppMenuModel()
        model.rows = rows
        model.send(.press)
        #expect(model.order == nil)
        model.point(at: rows[0].id)
        model.send(.press)
        #expect(model.order == nil)
        model.move(by: 1)
        model.send(.press)
        let order = model.order
        #expect(order?.row == rows[1].id)
        model.send(.press)
        #expect(model.order != order, "The same key twice is two orders")
    }

    @Test("The menu is closed when its action runs")
    func closesFirst() async {
        var steps: [String] = []
        let model = AppMenuModel { steps.append("close") }
        await withCheckedContinuation { done in
            model.perform {
                steps.append("action")
                done.resume()
            }
        }
        #expect(steps == ["close", "action"])
    }

    @Test("The open menu closes first, and the next one opens in a later update")
    func oneMenuAtATime() async throws {
        var steps: [String] = []
        let isOpen = Binding(get: { false }, set: { steps.append("second \($0)") })
        let first = AppMenuModel { steps.append("first closes") }
        first.appeared()
        AppMenuModel.open(isOpen)
        #expect(steps == ["first closes"], "SwiftUI shows a menu again that another one replaces at once")
        for _ in 0..<100 where steps.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(steps == ["first closes", "second true"])

        first.disappeared()
        steps = []
        AppMenuModel.open(isOpen)
        #expect(steps == ["second true"])
    }

    @Test("Rows report themselves from top to bottom, and a group adds its own when it opens")
    func rowsAreInOrder() async throws {
        let model = AppMenuModel()
        let log = Log()
        let host = try HostedMenu(
            VStack(spacing: 0) {
                Button("One") { log.add("one") }
                MenuDivider()
                Toggle("Two", isOn: .constant(true)).disabled(true)
                MenuGroup("More") { MenuChoice("Inner", isCurrent: false) { log.add("inner") } }
                MenuFact("A fact", systemImage: "circle")
                Button("Last") { log.add("last") }
            }
            .buttonStyle(AppMenuButtonStyle())
            .toggleStyle(AppMenuToggleStyle())
            .environment(\.appMenu, model)
            .onPreferenceChange(AppMenuRowsKey.self) { model.rows = $0 }
        )
        defer { host.close() }
        host.settle { model.rows.count == 4 }
        #expect(model.rows.map(\.isOff) == [false, true, false, false])
        #expect(model.rows.map(\.isCurrent) == [false, true, false, false])

        // The keyboard opens the group, goes into it and takes what is there.
        model.move(by: 1)
        model.move(by: 1)
        model.send(.open)
        host.settle { model.rows.count == 5 }
        #expect(model.rows.count == 5)
        model.move(by: 1)
        model.send(.press)
        // The action waits in the main queue, which only an `await` lets go on.
        for _ in 0..<100 where log.entries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(log.entries == ["inner"])

        // The left arrow closes a group, and does nothing to another row.
        model.send(.close)
        host.settle(turns: 10)
        #expect(model.rows.count == 5)
        model.move(by: -1)
        model.send(.close)
        host.settle { model.rows.count == 4 }
        #expect(model.rows.count == 4)
    }

    @Test("The models of App Studio start at the one in use")
    func modelInUse() throws {
        let runtime = try #require(AgentRuntimeAdapterRegistry.runtimeIDs.first)
        let models = RuntimeModelAvailability.models(
            for: runtime, cache: RuntimeSettingsSnapshotStore.runtimeSnapshot().runtimeModelCache
        )
        let inUse = try #require(models.last)
        let picker = WorkspaceAppStudioModelPicker(
            runtimeID: .constant(runtime.rawValue), model: .constant(inUse), cacheRevision: 0
        )
        let model = AppMenuModel()
        let host = try HostedMenu(
            VStack(spacing: 0) { picker.choices }
                .buttonStyle(AppMenuButtonStyle())
                .environment(\.appMenu, model)
                .onPreferenceChange(AppMenuRowsKey.self) { model.rows = $0 }
        )
        defer { host.close() }
        host.settle { model.rows.count >= models.count }
        #expect(model.rows.filter(\.isCurrent).count == 1)
        #expect(model.rows.last?.isCurrent == true)
    }

    @Test("Return takes the chosen row, and with none the row that has it as its shortcut", arguments: [0, 2])
    func returnKey(downs: Int) async throws {
        let log = Log()
        let host = try HostedMenu(
            AppMenuList(name: nil, startsAtCurrent: false, content: {
                Button("Open") { log.add("open") }.menuShortcut(.return, modifiers: [])
                Button("Pin") { log.add("pin") }
                Button("Delete") { log.add("delete") }.menuShortcut(.delete, modifiers: [])
            }, onClose: { log.add("close") })
        )
        defer { host.close() }
        // The list asks for the keyboard a moment after it is shown.
        try await Task.sleep(for: .milliseconds(150))
        for _ in 0..<downs {
            try host.press(125, "\u{F701}", modifiers: [.numericPad, .function])
            try await Task.sleep(for: .milliseconds(20))
        }
        try host.press(36, "\r")
        for _ in 0..<100 where log.entries.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(log.entries == ["close", downs == 0 ? "open" : "pin"])
    }

    @Test("In a sheet, a choice of the menu opens the next sheet")
    func choiceInASheet() async throws {
        let state = SheetMenuState()
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SheetWithMenu(state: state))
        defer { window.contentView = nil; window.close() }
        window.orderBack(nil)
        func wait(_ done: () -> Bool) async throws {
            for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        }

        try await wait { window.attachedSheet != nil }
        let sheet = try #require(window.attachedSheet)
        try await Task.sleep(for: .milliseconds(300))
        // The window of a suite that runs at the same time closes the menu, as
        // any other window does. Nothing was chosen then, so it opens again.
        for _ in 0..<20 where !state.didChoose {
            state.isMenuOpen = true
            try await wait { sheet.childWindows?.isEmpty == false || !state.isMenuOpen }
            guard let menu = sheet.childWindows?.first else { continue }
            // The list asks for the keyboard a moment after it is shown.
            try await Task.sleep(for: .milliseconds(300))
            for (code, characters) in [(UInt16(125), "\u{F701}"), (36, "\r")] where state.isMenuOpen {
                menu.sendEvent(try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: menu.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
                )))
                try await Task.sleep(for: .milliseconds(20))
            }
            try await wait { !state.isMenuOpen }
        }
        try #require(state.didChoose, "No key reached the menu")
        try await wait { sheet.attachedSheet != nil }
        #expect(!state.isMenuOpen)
        #expect(sheet.attachedSheet != nil, "The choice was lost with the menu")
    }

    // MARK: The right button

    @Test("The right click opens the menu, and the left one reaches what is in front")
    func rightClickOpens() async throws {
        let log = Log()
        let host = try HostedMenu(
            Button { log.add("button") } label: { Color.gray.frame(width: 200, height: 80) }
                .buttonStyle(.plain)
                .appContextMenu { Button("Item") {} }
        )
        defer { host.close() }
        let place = try #require(host.first(AppMenuPlaceView.self))
        var opened: [CGPoint] = []
        place.onOpen = { opened.append($0) }
        let point = NSPoint(x: 30, y: 60)

        #expect(try !AppMenuRightButton.shared.handle(host.event(.leftMouseDown, at: point)))
        #expect(try !AppMenuRightButton.shared.handle(host.event(.rightMouseDown, at: point)), "The event goes on")
        #expect(
            try AppMenuRightButton.shared.handle(host.event(.leftMouseDown, at: point, modifiers: .control)),
            "A button would take it for a click"
        )
        for _ in 0..<100 where opened.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(opened == [CGPoint(x: 30, y: 20), CGPoint(x: 30, y: 20)], "From the top, as SwiftUI counts")

        try host.send(.leftMouseDown, at: point)
        try host.send(.leftMouseUp, at: point)
        host.settle { !log.entries.isEmpty }
        #expect(log.entries == ["button"])
    }

    @Test("Text that can be selected keeps its clicks and the menu of the system")
    func textKeepsItsMenu() throws {
        let alone = try HostedMenu(TextProbe().frame(width: 200, height: 40).padding(.bottom, 40))
        defer { alone.close() }
        #expect(alone.hit(NSPoint(x: 100, y: 60)) is NSTextView, "\(String(describing: alone.first(TextProbe.NSViewType.self)?.frame))")
        let host = try HostedMenu(
            TextProbe().frame(width: 200, height: 40).padding(.bottom, 40).appContextMenu { Button("Item") {} }
        )
        defer { host.close() }
        #expect(host.first(AppMenuPlaceView.self) != nil)
        #expect(host.hit(NSPoint(x: 100, y: 60)) is NSTextView)
        let button = AppMenuRightButton.shared
        #expect(try button.place(at: host.event(.rightMouseDown, at: NSPoint(x: 100, y: 60))) == nil)
        #expect(try button.place(at: host.event(.rightMouseDown, at: NSPoint(x: 100, y: 20))) != nil)
    }

    @Test("Of two menus the inner one opens, and a panel covers those below it")
    func theFrontOneOpens() throws {
        let nested = try HostedMenu(
            HStack(spacing: 0) {
                Color.gray.frame(width: 100).appContextMenu { Button("Inner") {} }
                Color.white.frame(width: 100)
            }
            .appContextMenu { Button("Outer") {} }
        )
        defer { nested.close() }
        let button = AppMenuRightButton.shared
        let inner = try button.place(at: nested.event(.rightMouseDown, at: NSPoint(x: 50, y: 40)))
        let outer = try button.place(at: nested.event(.rightMouseDown, at: NSPoint(x: 150, y: 40)))
        #expect(inner?.frame.width == 100)
        #expect(outer?.frame.width == 200)

        let covered = try HostedMenu(
            Color.gray.appContextMenu { Button("Below") {} }
                .overlay(alignment: .leading) { Color.white.frame(width: 100).coversAppContextMenus() }
        )
        defer { covered.close() }
        #expect(try button.place(at: covered.event(.rightMouseDown, at: NSPoint(x: 50, y: 40)))?.onOpen == nil)
        #expect(try button.place(at: covered.event(.rightMouseDown, at: NSPoint(x: 150, y: 40)))?.onOpen != nil)
    }

    @Test("A row that is scrolled away does not answer for what is shown in its place")
    func onlyWhatIsShown() throws {
        let host = try HostedMenu(
            VStack(spacing: 0) {
                Color.white.frame(height: 40)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0..<20, id: \.self) { _ in Color.gray.frame(height: 30).appContextMenu { Button("Row") {} } }
                    }
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: 40)
            }
        )
        defer { host.close() }
        let button = AppMenuRightButton.shared
        #expect(try button.place(at: host.event(.rightMouseDown, at: NSPoint(x: 100, y: 60))) == nil)
        #expect(try button.place(at: host.event(.rightMouseDown, at: NSPoint(x: 100, y: 20))) != nil)
    }

    @Test("A menu without items does not open")
    func onlyWhereThereIsAMenu() throws {
        let off = try HostedMenu(Color.gray.appContextMenu(isOn: false) { Button("Item") {} })
        defer { off.close() }
        #expect(off.first(AppMenuPlaceView.self) == nil)
    }

    // MARK: Every menu

    @Test("No view of the window has a menu that macOS draws")
    func noMenuOfTheSystem() throws {
        // Not in this window: Settings, and a store that did not open.
        let elsewhere: Set = ["SettingsView.swift", "StoreStartupBlockedView.swift"]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = FileManager.default.enumerator(at: root.appendingPathComponent("Astra"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && !elsewhere.contains($0.lastPathComponent) } ?? []
        #expect(files.count > 300)
        var violations: [String] = []
        for file in files {
            for (index, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() where line.contains("enu") {
                let code = line.components(separatedBy: "//").first ?? line
                if code.range(of: #"(?<![A-Za-z.])Menu(\([^)]*\))? ?\{|\.contextMenu ?[\{(]|pickerStyle\(\.menu\)"#, options: .regularExpression) != nil {
                    violations.append("\(file.lastPathComponent):\(index + 1)  \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(violations.isEmpty, "Use AppMenu, appContextMenu or MenuField:\n\(violations.joined(separator: "\n"))")
    }
}

@MainActor
private final class Log {
    private(set) var entries: [String] = []
    func add(_ entry: String) { entries.append(entry) }
}

@MainActor
@Observable
private final class SheetMenuState {
    var isMenuOpen = false
    @ObservationIgnored var didChoose = false
}

private struct SheetWithMenu: View {
    @Bindable var state: SheetMenuState
    @State private var showsNext = false

    var body: some View {
        Color.gray.frame(width: 400, height: 300).sheet(isPresented: .constant(true)) {
            AppMenu(isPresented: $state.isMenuOpen) {
                Button("Create…") {
                    state.didChoose = true
                    showsNext = true
                }
            } label: { Text("New") }
                .frame(width: 300, height: 200)
                .sheet(isPresented: $showsNext) { Text("Next").frame(width: 200, height: 100) }
        }
    }
}

private struct TextProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView()
        view.string = "Words to select"
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {}
}

/// A window off every display that never becomes key: events reach it only
/// through `sendEvent`, so nothing here touches the user's own windows.
@MainActor
private final class HostedMenu {
    private let window: NSWindow
    private let content: NSView

    init(_ view: some View) throws {
        let host = FirstMouseHostingView(rootView: AnyView(
            view.frame(width: 200, height: 80, alignment: .topLeading)
        ))
        content = host
        window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 80),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        window.displayIfNeeded()
        settle(turns: 10)
    }

    /// What AppKit would send a click to.
    func hit(_ point: NSPoint) -> NSView? { window.contentView?.hitTest(point) }

    func send(_ type: NSEvent.EventType, at point: NSPoint) throws { window.sendEvent(try event(type, at: point)) }

    func event(_ type: NSEvent.EventType, at point: NSPoint, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    func press(_ code: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) throws {
        window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        )))
    }

    /// Turns the run loop until `done`, counting turns and not seconds.
    func settle(turns: Int = 100, until done: () -> Bool = { false }) {
        for _ in 0..<turns {
            if done() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
    }

    func first<Found: NSView>(_ type: Found.Type) -> Found? { Self.first(type, in: content) }

    private static func first<Found: NSView>(_ type: Found.Type, in view: NSView) -> Found? {
        if let found = view as? Found { return found }
        for subview in view.subviews { if let found = first(type, in: subview) { return found } }
        return nil
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

private final class FirstMouseHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
