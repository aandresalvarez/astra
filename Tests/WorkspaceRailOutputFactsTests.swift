import Foundation
import Testing
@testable import ASTRA

// The details of a task read these facts on every body pass. On a task with
// 30,000 output files, deduplicating them and counting their names there held
// the main thread for seconds at a time, again and again. That work happens
// once, off the main actor, when the facts are made.
@Suite("Rail output facts")
@MainActor
struct WorkspaceRailOutputFactsTests {
    private typealias Rail = WorkspaceRailSectionPresentation

    @Test("The facts hold each path once, in order, and the names that two files share")
    func factsAreReadyForTheRows() {
        let paths = ["/t/a/report.md", "/t/b/report.md", "/t/a/report.md", "", "/t/c/notes.txt", "/t/d/REPORT.md"]
            + (0..<20).map { "/t/run/\($0).json" }
        let facts = Rail.OutputFacts(files: paths.map { Rail.OutputFile(path: $0) })

        var seen = Set<String>()
        #expect(facts.files.map(\.path) == paths.filter { !$0.isEmpty && seen.insert($0).inserted })
        #expect(facts.duplicateNames == ["report.md"])
        #expect(Rail.OutputFacts().files.isEmpty)
    }

    @Test("The facts read from the files of a task are ready too")
    func readFactsAreReady() {
        let items = ["/t/a/report.md", "/t/b/report.md", "/t/c/notes.txt"].map {
            TaskFileItem(path: $0, source: "output")
        }
        let facts = WorkspaceRailOutputPresentation.facts(from: TaskHeaderFilesReader.Facts(items: items, activityDates: [:]))
        #expect(facts.duplicateNames == ["report.md"])
        #expect(facts.files.count == 3)
    }
}
