import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// A control asks its binding again after the model was removed, before the
/// page around it is gone.
@Suite("Bindings to a model", .serialized)
@MainActor
struct ModelBindingTests {
    @Test("After the removal a binding gives what was there last, and takes nothing")
    func afterTheRemoval() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        routine.isEnabled = true
        try fixture.context.save()
        var taken: [Bool] = [], reads = 0
        let isOn = Binding(of: routine, get: { reads += 1; return routine.isEnabled }, set: { taken.append($0) })
        let timing = Binding(of: routine, get: { RoutineTiming(routine) }, set: { _ in })
        let before = timing.wrappedValue
        isOn.wrappedValue = false
        routine.isEnabled = false
        #expect(!isOn.wrappedValue && taken == [false])

        fixture.context.delete(routine)
        try fixture.context.save()
        reads = 0
        #expect(timing.wrappedValue == before)
        #expect(isOn.wrappedValue)
        isOn.wrappedValue = false
        #expect(reads == 0 && taken == [false])
    }

    @Test("No binding of the pages reads a model without that check")
    func sources() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent("Astra/Views/Navigation")
        let binding = try Regex(#"Binding\(\s*get:\s*\{[^}]*\b(routine|workspace|task|app|schedule)\b[^}]*\}"#)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(files.count > 50)
        for file in files {
            let found = try String(contentsOf: file, encoding: .utf8).matches(of: binding).map { String($0.output[0].substring ?? "") }
            #expect(found.isEmpty, "\(file.lastPathComponent): use Binding(of:get:set:)")
        }
    }
}
