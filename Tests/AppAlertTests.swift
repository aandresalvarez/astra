import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ASTRA

// One at a time: the sheets need the run loop of the main thread.
@Suite("App alert", .serialized)
@MainActor
struct AppAlertTests {
    // MARK: The answers

    @Test("Return never presses by itself what cannot be undone")
    func returnIsSafe() {
        let delete = AppAlert("Delete?") {
            AppAlertButton("Delete", role: .destructive)
            AppAlertButton.cancel
        }
        #expect(delete.defaultButton == nil)
        #expect(delete.buttons.map(delete.key) == [nil, .cancelAction])

        let save = AppAlert("Save?") {
            AppAlertButton("Save")
            AppAlertButton("Don’t save", role: .destructive, shortcut: KeyboardShortcut("d"))
            AppAlertButton.cancel
        }
        #expect(save.defaultButton?.title == "Save")
        #expect(save.buttons.map(save.key) == [.defaultAction, KeyboardShortcut("d"), .cancelAction])

        let message = AppAlert("Not done", "Why")
        #expect(message.buttons.map(message.key) == [.defaultAction], "A lone OK takes Return, and Escape too")
        #expect(message.cancelButton?.title == "OK")

        let guarded = AppAlert("Continue?") {
            AppAlertButton("Continue")
            AppAlertButton("Cancel", role: .cancel, isDefault: true)
        }
        #expect(guarded.defaultButton?.title == "Cancel")
        #expect(guarded.key(of: guarded.buttons[0]) == nil)
    }

    @Test("The way out is at the left and the answer of Return at the right, in any order of the code")
    func oneOrder() {
        func row(@AppAlertButtons _ buttons: () -> [AppAlertButton]) -> [String] {
            AppAlert("?", buttons: buttons).row.map(\.title)
        }
        #expect(row {
            AppAlertButton("Save")
            AppAlertButton("Don’t save", role: .destructive)
            AppAlertButton.cancel
        } == ["Cancel", "Don’t save", "Save"])
        #expect(row {
            AppAlertButton.cancel
            AppAlertButton("Rename")
        } == ["Cancel", "Rename"])
        #expect(row {
            AppAlertButton("Open")
            AppAlertButton("Show in Finder")
            AppAlertButton("Close", role: .cancel)
        } == ["Close", "Show in Finder", "Open"])
        #expect(row {
            AppAlertButton("Delete", role: .destructive)
            AppAlertButton.cancel
        } == ["Cancel", "Delete"])
    }

    @Test("Return keeps both workspaces: to replace one deletes its tasks")
    func importOfTheSameWorkspace() {
        var answers: [TaskLifecycleCoordinator.DuplicateAction] = []
        let alert = WorkspaceDuplicateActionPrompt.alert(name: "Example", existingTaskCount: 3) { answers.append($0) }
        #expect(alert.defaultButton?.title == "Keep Both")
        #expect(alert.cancelButton?.title == "Skip")
        #expect(alert.row.map(\.title) == ["Skip", "Replace", "Keep Both"])
        #expect(alert.row.map(alert.key) == [.cancelAction, nil, .defaultAction])
        alert.row.forEach { $0.action() }
        #expect(answers == [.skip, .replace, .duplicate])
    }

    // MARK: In a window

    @Test("The alert is a sheet: Return and Escape answer it, and its action runs before it closes")
    func sheetAnswers() async throws {
        for (key, expected) in [(Key.return, "Rename Old name true"), (.escape, "Cancel Old name true")] {
            let model = AlertModel()
            let window = try HostedAlert(AlertHost(model: model))
            defer { window.close() }
            #expect(window.sheet == nil)
            model.name = "Old name"
            try await window.settle { window.sheet != nil }
            let sheet = try #require(window.sheet)
            #expect(sheet.frame.width == AppAlertCard.width)
            try window.press(key)
            try await window.settle { window.sheet == nil }
            #expect(model.log == [expected])
            #expect(model.name == nil)
            #expect(window.sheet == nil)
        }
    }

    @Test("Return does nothing when the only answer deletes something")
    func returnDoesNotDelete() async throws {
        let model = AlertModel()
        let window = try HostedAlert(AlertHost(model: model))
        defer { window.close() }
        model.asksToDelete = true
        try await window.settle { window.sheet != nil }
        try window.press(.return)
        try await window.settle(turns: 20)
        #expect(model.log.isEmpty)
        #expect(window.sheet != nil)
        try window.press(.escape)
        try await window.settle { window.sheet == nil }
        #expect(!model.asksToDelete)
    }

    @Test("Return in the field accepts what was typed, once")
    func returnInTheField() async throws {
        let model = AlertModel()
        let window = try HostedAlert(AlertHost(model: model))
        defer { window.close() }
        model.draft = "Old"
        model.asksForName = true
        try await window.settle { window.sheet != nil }
        let sheet = try #require(window.sheet)
        try await window.settle(turns: 20)
        let field = try #require(HostedAlert.first(NSTextField.self, in: sheet.contentView))
        sheet.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("New", replacementRange: editor.selectedRange())
        HostedAlert.enter(.return, in: sheet)
        try await window.settle { window.sheet == nil }
        #expect(model.log == ["Saved New"])
        #expect(window.sheet == nil)
    }

    @Test("An answer can bring another alert, or the same one with other words")
    func alertAfterAlert() async throws {
        let model = AlertModel()
        let window = try HostedAlert(AlertHost(model: model))
        defer { window.close() }
        model.name = "First"
        model.onRename = { model.failure = "Not saved" }
        try await window.settle { window.sheet != nil }
        let first = window.sheet
        try window.press(.return)
        try await window.settle { window.sheet != nil && window.sheet !== first }
        #expect(window.sheet != nil)
        #expect(window.sheet !== first)
        try window.press(.escape)
        try await window.settle { window.sheet == nil }
        #expect(model.failure == nil)

        model.onRename = { Task { @MainActor in model.name = "Second" } }
        model.name = "First"
        try await window.settle { window.sheet != nil }
        try window.press(.return)
        try await window.settle(turns: 200) { model.name == "Second" && window.sheet != nil }
        try await window.settle(turns: 60)
        #expect(window.sheet != nil)
        try window.press(.escape)
        try await window.settle { window.sheet == nil }
        #expect(model.log.last == "Cancel Second true")
    }

    @Test("The crash offer goes away with its answer, and one that fails says why", arguments: [Key.return, .escape])
    fileprivate func crashOffer(key: Key) async throws {
        let defaults = InMemoryDefaults()
        // The offer is stored, and after that nothing is.
        let ledger = FeedbackCrashOfferService(
            defaults: defaults, key: "ledger", fingerprint: { _ in String(repeating: "a", count: 64) },
            writeData: { data in
                guard defaults.data(forKey: "ledger") == nil else { return false }
                defaults.set(data, forKey: "ledger")
                return true
            }
        )
        let report = CrashReportSummary(
            url: URL(fileURLWithPath: "/tmp/ASTRA.crash"), appName: "ASTRA", modifiedAt: .now, sizeBytes: 1
        )
        let model = CrashOfferModel()
        model.offer = try #require(try await ledger.claimOffer(from: [report]))
        var declines = 0
        model.onDecline = { offer in
            declines += 1
            do { try ledger.decline(offer) } catch { model.failure = "Not stored" }
        }
        model.onReport = { _ in Task { @MainActor in model.failure = "Not prepared" } }
        let window = try HostedAlert(CrashOfferHost(model: model))
        defer { window.close() }
        try await window.settle { window.sheet != nil }
        let offer = try #require(window.sheet)

        try window.press(key)
        try await window.settle { window.sheet != nil && window.sheet !== offer }
        #expect(model.offer == nil)
        #expect(model.failure == (key == .escape ? "Not stored" : "Not prepared"))
        #expect(declines == (key == .escape ? 1 : 0), "To close the offer is not to decline it")
        #expect(window.sheet != nil)
        #expect(window.sheet !== offer, "The reason has to take the place of the offer")

        try window.press(.return)
        try await window.settle { window.sheet == nil }
        #expect(model.failure == nil)
        #expect(window.sheet == nil)

        guard key == .return else { return }
        model.onReport = { _ in Task { @MainActor in model.isReporting = true } }
        model.offer = try #require(try await FeedbackCrashOfferService(
            defaults: defaults, key: "other ledger", fingerprint: { _ in String(repeating: "b", count: 64) }
        ).claimOffer(from: [report]))
        try await window.settle { window.sheet != nil }
        let second = try #require(window.sheet)
        try window.press(.return)
        try await window.settle { window.sheet != nil && window.sheet !== second }
        #expect(window.sheet != nil)
        #expect(window.sheet !== second, "The report has to take the place of the offer")
    }

    @Test("A long message scrolls and a short one takes only its lines")
    func messageHeight() {
        func height(_ message: String?) -> CGFloat {
            let host = NSHostingView(rootView: AppAlertCard(alert: AppAlert("Title", message)) { _ in })
            return host.fittingSize.height
        }
        let (none, short) = (height(nil), height("One line."))
        let (three, long) = (height("One\nTwo\nThree"), height(Array(repeating: "Line", count: 200).joined(separator: "\n")))
        #expect(none < short)
        #expect(short < three)
        #expect(three < long)
        #expect(long - none <= AppAlertCard.maxMessageHeight + 20)
    }

    // MARK: Code that waits

    @Test("Code that waits gets the answer, over a window and without one")
    func modalAnswer() throws {
        for hasWindow in [true, false] {
            for (key, expected) in [(Key.return, "Save"), (.escape, "Cancel")] {
                let window = try HostedAlert(Color.clear)
                defer { window.close() }
                var isAnswered = false
                var wasSheet = false
                let alert = AppAlert("Save your changes?", "They are lost.") {
                    AppAlertButton("Save")
                    AppAlertButton("Don’t save", role: .destructive)
                    AppAlertButton.cancel
                }
                let answer = alert.answer(
                    over: hasWindow ? window.window : nil,
                    waiting: .init(
                        start: { panel in
                            if !hasWindow { panel.setFrameOrigin(NSPoint(x: -10000, y: -10000)) }
                            Self.turnRunLoop(10)
                            wasSheet = panel.sheetParent != nil
                            HostedAlert.press(key, in: panel)
                            Self.turnRunLoop(100) { isAnswered }
                        },
                        stop: { isAnswered = true }
                    )
                )
                #expect(answer?.title == expected)
                #expect(wasSheet == hasWindow)
                #expect(window.sheet == nil, "The next alert must find the window free")
            }
        }
    }

    private static func turnRunLoop(_ turns: Int, until done: () -> Bool = { false }) {
        for _ in 0..<turns where !done() { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    // MARK: Every alert

    @Test("No view of the window has an alert that macOS draws")
    func noAlertOfTheSystem() throws {
        // Not in this window: the logs, a store that did not open, and an app that
        // is not installed yet.
        let elsewhere: Set = ["LogViewerView.swift", "StoreStartupBlockedView.swift", "ApplicationsFolderMover.swift"]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = FileManager.default.enumerator(at: root.appendingPathComponent("Astra"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && !elsewhere.contains($0.lastPathComponent) } ?? []
        #expect(files.count > 300)
        var violations: [String] = []
        for file in files {
            for (index, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? line
                if [".alert(", ".confirmationDialog(", "NSAlert("].contains(where: code.contains) {
                    violations.append("\(file.lastPathComponent):\(index + 1)  \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(violations.isEmpty, "Use appAlert or AppAlert.runModal:\n\(violations.joined(separator: "\n"))")
    }
}

private enum Key {
    case `return`, escape

    var code: UInt16 { self == .return ? 36 : 53 }
    var characters: String { self == .return ? "\r" : "\u{1b}" }
}

@MainActor
@Observable
private final class AlertModel {
    var name: String?
    var asksToDelete = false
    var asksForName = false
    var draft = ""
    var failure: String?
    var log: [String] = []
    @ObservationIgnored var onRename: () -> Void = {}

    /// What an action still finds when it runs.
    func add(_ answer: String) { log.append("\(answer) \(name ?? "nothing") \(name != nil)") }
}

private struct AlertHost: View {
    @Bindable var model: AlertModel

    var body: some View {
        Color.clear
            .appAlert(item: $model.name) { name in
                AppAlert("Rename \(name)", "Enter a new name.") {
                    AppAlertButton("Cancel", role: .cancel) { model.add("Cancel") }
                    AppAlertButton("Rename") {
                        model.add("Rename")
                        model.onRename()
                    }
                }
            }
            .appAlert(isPresented: $model.asksToDelete) {
                AppAlert("Delete?") {
                    AppAlertButton("Delete", role: .destructive) { model.add("Delete") }
                    AppAlertButton.cancel
                }
            }
            .appAlert(item: $model.failure) { AppAlert("Not saved", $0) }
            .appAlert(isPresented: $model.asksForName) {
                AppAlert("Name?", field: .init(name: "Name", text: $model.draft)) {
                    AppAlertButton.cancel
                    AppAlertButton("Save") { model.log.append("Saved \(model.draft)") }
                }
            }
    }
}

@MainActor
@Observable
private final class CrashOfferModel {
    var offer: FeedbackCrashOffer?
    var failure: String?
    var isReporting = false
    @ObservationIgnored var onReport: (FeedbackCrashOffer) -> Void = { _ in }
    @ObservationIgnored var onDecline: (FeedbackCrashOffer) -> Void = { _ in }
}

private struct CrashOfferHost: View {
    @Bindable var model: CrashOfferModel

    var body: some View {
        Color.clear.sheet(isPresented: $model.isReporting) { Text("Report") }.modifier(ContentFeedbackAlertsModifier(
            hasCompletedOnboarding: false,
            offer: $model.offer,
            errorMessage: $model.failure,
            checkForOffer: {},
            presentOffer: { model.offer.map(model.onReport) },
            declineOffer: { model.offer.map(model.onDecline) }
        ))
    }
}

/// A window off every display that never becomes key.
@MainActor
private final class HostedAlert {
    let window: NSWindow

    init(_ view: some View) throws {
        window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        window.displayIfNeeded()
    }

    var sheet: NSWindow? { window.attachedSheet }

    func press(_ key: Key) throws { Self.press(key, in: try #require(sheet)) }

    static func press(_ key: Key, in window: NSWindow) {
        guard let event = event(key, in: window) else { return }
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }

    /// Straight to what has the focus, as a key without ⌘ goes.
    static func enter(_ key: Key, in window: NSWindow) {
        if let event = event(key, in: window) { window.sendEvent(event) }
    }

    private static func event(_ key: Key, in window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: key.characters,
            charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.code
        )
    }

    static func first<Found: NSView>(_ type: Found.Type, in view: NSView?) -> Found? {
        guard let view else { return nil }
        if let found = view as? Found { return found }
        for subview in view.subviews { if let found = first(type, in: subview) { return found } }
        return nil
    }

    func settle(turns: Int = 300, until done: () -> Bool = { false }) async throws {
        for _ in 0..<turns {
            if done() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func close() {
        if let sheet { window.endSheet(sheet) }
        window.contentView = nil
        window.close()
    }
}
