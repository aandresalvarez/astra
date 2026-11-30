import Foundation
import Testing
@testable import ASTRA

// The rail asks for its boxes on every body pass. On a task with 30,000 output
// files, deduplicating them and counting their names there held the main
// thread for seconds at a time, again and again. That work now happens once,
// off the main actor, where the rail reads the facts.
@Suite("Rail outputs box")
@MainActor
struct WorkspaceRailOutputsBoxTests {
    private typealias Rail = WorkspaceRailSectionPresentation

    @Test("Facts prepared where they are read give the box the raw list gives")
    func preparedFactsGiveTheSameBox() {
        let paths = ["/t/a/report.md", "/t/b/report.md", "/t/a/report.md", "", "/t/c/notes.txt", "/t/d/REPORT.md"]
            + (0..<20).map { "/t/run/\($0).json" }
        let raw = Rail.OutputFacts(files: paths.map { Rail.OutputFile(path: $0) })
        let prepared = raw.preparedForRail()

        var seen = Set<String>()
        #expect(prepared.files.map(\.path) == paths.filter { !$0.isEmpty && seen.insert($0).inserted })
        #expect(prepared.duplicateNames == ["report.md"])
        #expect(raw.duplicateNames == nil)
        #expect(Rail.outputsBox(prepared) == Rail.outputsBox(raw))
        #expect(Rail.outputsBox(prepared)?.rows.first?.title == "a/report.md")
        #expect(Rail.outputsBox(Rail.OutputFacts().preparedForRail()) == nil)
    }

    @Test("The facts the rail caches arrive prepared")
    func readFactsArePrepared() {
        let items = ["/t/a/report.md", "/t/b/report.md", "/t/c/notes.txt"].map {
            TaskFileItem(path: $0, source: "output")
        }
        let facts = WorkspaceRailOutputPresentation.facts(from: TaskHeaderFilesReader.Facts(items: items, activityDates: [:]))
        #expect(facts.duplicateNames == ["report.md"])
        #expect(facts.files.count == 3)
    }
}
