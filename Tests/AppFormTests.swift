import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ASTRA

// One at a time: a window needs the run loop of the main thread.
@Suite("App form", .serialized)
@MainActor
struct AppFormTests {
    @Test("The arrows go through the values of a choice and stop at both ends")
    func choiceStopsAtTheEnds() {
        let values = ["Ask", "Auto", "Custom"]
        #expect(FormChoice.value(after: "Ask", by: 1, in: values) == "Auto")
        #expect(FormChoice.value(after: "Custom", by: -1, in: values) == "Auto")
        #expect(FormChoice.value(after: "Ask", by: -1, in: values) == nil)
        #expect(FormChoice.value(after: "Custom", by: 1, in: values) == nil)
        #expect(FormChoice.value(after: "Missing", by: 1, in: values) == nil)
    }

    @Test("Return presses the main button, with what the field has by then")
    func returnPressesTheMainButton() async throws {
        let model = FormModel()
        let form = try HostedForm(SampleForm(model: model))
        defer { form.close() }
        try await form.settle { form.first(NSTextField.self, where: \.isEditable) != nil }
        let field = try #require(form.first(NSTextField.self, where: \.isEditable))
        form.window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("New name", replacementRange: editor.selectedRange())
        #expect(form.pressReturn())
        try await form.settle { !model.saved.isEmpty }
        #expect(model.saved == ["New name"])
    }

    @Test("A form has no field and no choice that macOS draws")
    func noControlsOfMacOS() async throws {
        let form = try HostedForm(SampleForm(model: FormModel()))
        defer { form.close() }
        try await form.settle { form.first(NSTextField.self, where: \.isEditable) != nil }
        let field = try #require(form.first(NSTextField.self, where: \.isEditable))
        #expect(!field.isBezeled)
        #expect(form.first(NSSegmentedControl.self) == nil)
    }

    @Test("The large forms take their groups, fields and choices from AppForm")
    func formsUseTheSharedParts() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Astra/Views")
        let files = [
            "NewWorkspaceSheet.swift", "WorkspaceDetailView.swift", "WorkspacePackSettingsSection.swift",
            "Components/AgentPolicySheet.swift",
        ]
        let system = ["GroupBox", ".roundedBorder", ".pickerStyle(.segmented)", "Picker(", "SecureField("]
        var violations: [String] = []
        for file in files {
            let text = try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? line
                if system.contains(where: code.contains) {
                    violations.append("\(file):\(index + 1)  \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(violations.isEmpty, "Use the parts of AppForm.swift:\n\(violations.joined(separator: "\n"))")
    }

    @Test("A screen can put the cursor in a field", arguments: FocusedField.Kind.allCases)
    func screenMovesTheCursor(kind: FocusedField.Kind) async throws {
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FocusedField(kind: kind))
        defer { window.contentView = nil; window.close() }
        window.orderBack(nil)
        for _ in 0..<100 where !(window.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(window.firstResponder is NSTextView)
    }

    @Test("A press on the box or on its words turns a checkbox")
    func checkboxTurns() async throws {
        let model = FormModel()
        let form = try HostedForm(SampleCheckbox(model: model))
        defer { form.close() }
        let content = try #require(form.window.contentView)
        for (x, isOn) in [(CGFloat(10), true), (90, false)] {
            try form.press(at: NSPoint(x: x, y: content.bounds.height - 15))
            try await form.settle { model.isShared == isOn }
            #expect(model.isShared == isOn)
        }
    }

    @Test("A checkbox that is off for now does not turn")
    func disabledCheckboxStays() async throws {
        let model = FormModel()
        let form = try HostedForm(SampleCheckbox(model: model).disabled(true))
        defer { form.close() }
        let content = try #require(form.window.contentView)
        try form.press(at: NSPoint(x: 10, y: content.bounds.height - 15))
        try await Task.sleep(for: .milliseconds(50))
        #expect(!model.isShared)
    }

    @Test("A part opens from its words, and a row of a card from any place of it")
    func partOpens() async throws {
        // Right of the words there is nothing to press, except in a row.
        for (rowInset, x, opens) in [(CGFloat?.none, CGFloat(40), true), (nil, 600, false), (12, 600, true), (12, 4, true)] {
            let model = FormModel()
            let form = try HostedForm(SampleDisclosure(model: model, rowInset: rowInset))
            defer { form.close() }
            let content = try #require(form.window.contentView)
            try form.press(at: NSPoint(x: x, y: content.bounds.height - 8))
            try await form.settle(turns: opens ? 300 : 10) { model.isOpen }
            #expect(model.isOpen == opens, "Row inset \(String(describing: rowInset)), pressed at \(x)")
            guard opens else { continue }
            try form.press(at: NSPoint(x: x, y: content.bounds.height - 8))
            try await form.settle { !model.isOpen }
            #expect(!model.isOpen)
        }
    }

    @Test("The arrows of a date move its chosen part, and the first day holds")
    func dateMoves() async throws {
        let calendar = Calendar.current
        let start = try #require(calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 8)))
        let firstDay = calendar.startOfDay(for: start)
        for (part, unit) in [(FormDateField.Part.time, Calendar.Component.hour), (.day, .month)] {
            let model = FormModel()
            model.date = start
            let form = try HostedForm(SampleDate(model: model, part: part, firstDate: part == .day ? firstDay : nil))
            defer { form.close() }
            try await form.settle { form.first(NSDatePicker.self) != nil }
            let picker = try #require(form.first(NSDatePicker.self))
            #expect(!picker.isBezeled)
            #expect(!picker.drawsBackground)
            #expect(picker.dateValue == start)

            // After the field there is the gap, and then the arrows.
            let field = picker.convert(picker.bounds, to: nil)
            let x = field.maxX + 13
            try form.press(at: NSPoint(x: x, y: field.midY + 7))
            let later = try #require(calendar.date(byAdding: unit, value: 1, to: start))
            try await form.settle { model.date == later }
            #expect(model.date == later)
            #expect(form.window.firstResponder === picker)

            try form.press(at: NSPoint(x: x, y: field.midY - 7))
            try await form.settle { model.date == start }
            #expect(model.date == start)

            guard part == .day else { continue }
            try form.press(at: NSPoint(x: x, y: field.midY - 7))
            try await form.settle(turns: 20) { model.date != start }
            #expect(model.date >= firstDay)

            // The year stays chosen also after the value has changed. Not with a
            // click: a field takes none in a window that is not key.
            model.date = start
            try await form.settle { picker.dateValue == start }
            for _ in 0..<2 { picker.keyDown(with: try form.rightArrow()) }
            for years in 1...2 {
                try form.press(at: NSPoint(x: x, y: field.midY + 7))
                let later = try #require(calendar.date(byAdding: .year, value: years, to: start))
                try await form.settle { model.date == later }
                #expect(model.date == later)
                try await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    @Test("A date shows what changed somewhere else")
    func dateFollowsItsValue() async throws {
        let model = FormModel()
        let form = try HostedForm(SampleDate(model: model, part: .time, firstDate: nil))
        defer { form.close() }
        try await form.settle { form.first(NSDatePicker.self) != nil }
        let picker = try #require(form.first(NSDatePicker.self))
        let other = model.date.addingTimeInterval(5_400)
        model.date = other
        try await form.settle { picker.dateValue == other }
        #expect(picker.dateValue == other)
    }

    @Test("The shared parts of a form do not line up by the baseline of a text")
    func partsStandAtTheTop() throws {
        // With text that can be selected, such a line never ends its layout and
        // the app stops. A view far above can make the text selectable.
        let parts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Astra/Views/Components")
        for file in ["AppForm.swift", "FormDateField.swift"] {
            #expect(!(try String(contentsOf: parts.appendingPathComponent(file), encoding: .utf8)).contains("TextBaseline"))
        }
    }

    @Test("A group reads its model together with the view around it")
    func groupBelongsToTheViewAround() {
        // Read later, by the group alone, a model could be one that was removed.
        var reads = 0
        func name() -> String { reads += 1; return "Name" }
        _ = FormGroup("Identity") { Text(name()) }
        #expect(reads == 1)
    }

    @Test("Only Settings has the boxes, the buttons and the fields of macOS")
    func controlsUseTheSharedLook() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Astra/Views")
        let files = try #require(FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter {
                $0.pathExtension == "swift"
                    && !["SettingsView.swift", "SettingsRuntimeTab.swift"].contains($0.lastPathComponent)
            }
        #expect(files.count > 100)
        let system = [
            ".buttonStyle(.bordered", ".buttonStyle(.link)", ".textFieldStyle(.roundedBorder)", "GroupBox",
            ".toggleStyle(.checkbox)", " DatePicker(", " Stepper(",
        ]
        // Their toggles are rows of a menu, which has its own look.
        let menus = [
            "ComposerToolbar.swift", "RoutineAgentMenu.swift", "WorkspaceFilesTreeView.swift", "WorkspaceFilesDocument.swift",
        ]
        var violations: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            // Usage is a window of its own, in the look of macOS.
            let found = file.lastPathComponent == "UsageDashboardView.swift" ? system : system + [".pickerStyle(.segmented)"]
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? line
                if found.contains(where: code.contains) { violations.append("\(file.lastPathComponent):\(index + 1)") }
            }
            // A toggle without a look is a checkbox of macOS.
            let hasToggle = text.contains(" Toggle(") && !menus.contains(file.lastPathComponent)
            if hasToggle, ![".formCheckbox()", ".formSwitch()", ".toggleStyle(.switch)"].contains(where: text.contains) {
                violations.append("\(file.lastPathComponent): a toggle without formCheckbox() or formSwitch()")
            }
            // The setup of a runtime is a part of Settings.
            let opens = (text.contains("DisclosureGroup(") || text.contains("DisclosureGroup {"))
                && file.lastPathComponent != "RuntimeSetupSection.swift"
            if opens, !text.contains(".formDisclosure(") {
                violations.append("\(file.lastPathComponent): a part that opens without formDisclosure()")
            }
        }
        #expect(violations.isEmpty, "Use FormGroup, FormChoice, formButton(), formField(), formCheckbox(), formDisclosure() and FormDateField:\n\(violations.joined(separator: "\n"))")
    }
}

/// A field of a screen that asks for the keyboard when it opens.
struct FocusedField: View {
    enum Kind: CaseIterable { case system, field, code, editor, key }

    let kind: Kind
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            switch kind {
            case .system: TextField("Name", text: $text).textFieldStyle(.roundedBorder)
            case .field: TextField("Name", text: $text).formField()
            case .code: TextField("Name", text: $text).formField(isCode: true).controlSize(.small)
            case .editor: TextEditor(text: $text).frame(height: 60).formEditor(placeholder: "Write here")
            case .key: SecretEntryField("Key", text: $text)
            }
        }
        .focused($isFocused)
        .frame(width: 300, height: 120)
        .onAppear { isFocused = true }
    }
}

@MainActor
@Observable
private final class FormModel {
    var name = "Old name"
    var mode = "Ask"
    var saved: [String] = []
    var isShared = false
    var isOpen = false
    var date = Date(timeIntervalSinceReferenceDate: 820_000_000)
}

private struct SampleDate: View {
    @Bindable var model: FormModel
    let part: FormDateField.Part
    let firstDate: Date?

    var body: some View {
        FormDateField("Time", part, selection: $model.date, from: firstDate)
            .frame(width: 620, height: 400, alignment: .topLeading)
    }
}

private struct SampleDisclosure: View {
    @Bindable var model: FormModel
    let rowInset: CGFloat?

    var body: some View {
        DisclosureGroup(isExpanded: $model.isOpen) {
            Text("What it opens")
        } label: {
            Text("Change included evidence")
        }
        .formDisclosure(rowInset: rowInset)
        .frame(width: 620, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct SampleCheckbox: View {
    @Bindable var model: FormModel

    var body: some View {
        Toggle("Shared across all workspaces", isOn: $model.isShared)
            .formCheckbox()
            .frame(width: 620, height: 30, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct SampleForm: View {
    @Bindable var model: FormModel

    var body: some View {
        VStack {
            FormGroup("Identity") {
                FormTextField("Name", text: $model.name)
                FormChoice("Mode", selection: $model.mode, values: ["Ask", "Auto"]) { $0 }
            }
            Button("Save") { model.saved.append(model.name) }
                .keyboardShortcut(.defaultAction)
                .formButton(.primary)
        }
        .formBackground()
    }
}

/// A window off every display that never becomes key.
@MainActor
private final class HostedForm {
    let window: NSWindow

    init(_ view: some View) throws {
        window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 620, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        window.displayIfNeeded()
    }

    /// As the key of a button: a window that is not key does not pass on the
    /// Return that its field leaves.
    func pressReturn() -> Bool {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ).map(window.performKeyEquivalent) ?? false
    }

    func rightArrow() throws -> NSEvent {
        let character = String(try #require(UnicodeScalar(NSRightArrowFunctionKey)))
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: 124
        ))
    }

    func press(at point: NSPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
    }

    func first<Found: NSView>(_ type: Found.Type, where matches: (Found) -> Bool = { _ in true }) -> Found? {
        var views = window.contentView.map { [$0] } ?? []
        while let view = views.popLast() {
            if let found = view as? Found, matches(found) { return found }
            views += view.subviews.reversed()
        }
        return nil
    }

    func settle(turns: Int = 300, until done: () -> Bool) async throws {
        for _ in 0..<turns where !done() { try await Task.sleep(for: .milliseconds(5)) }
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}
