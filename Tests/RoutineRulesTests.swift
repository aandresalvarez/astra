import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// What the pages say about a routine.
@Suite("Words and rules of routines")
@MainActor
struct RoutineRulesTests {
    private typealias Fixture = RoutinePagesFixture

    private static let jira = RoutineStop(name: "Jira", need: .key, notice: .repair(Fixture.problem()))

    // MARK: The line under the name

    private func line(_ change: (inout RoutineStateLine) -> Void) -> String {
        var line = RoutineStateLine(hasRun: true, when: "Every day at 8:00", next: "tomorrow at 8:00")
        change(&line)
        return line.text
    }

    @Test("The line says when it runs, and whether it does")
    func stateLine() {
        #expect(line { _ in } == "Every day at 8:00. It runs again tomorrow at 8:00.")
        #expect(line { $0.hasRun = false } == "Every day at 8:00. It runs for the first time tomorrow at 8:00.")
        #expect(line { $0.isOn = false } == "Off. It does not run until you turn it on.")
        // The clock still starts it.
        #expect(line { $0.stop = Self.jira }
            == "Every day at 8:00. The last run stopped, because Jira does not work. It runs again tomorrow at 8:00.")
        #expect(line { ($0.stop, $0.next) = (Self.jira, nil) }
            == "Every day at 8:00. The last run stopped, because Jira does not work.")
        #expect(line { $0.isArchived = true } == "Stopped, because this workspace is archived.")
        #expect(line { $0.next = nil } == "Every day at 8:00.")
        // It does not run, so what is in its way is no news.
        #expect(line { ($0.isOn, $0.stop) = (false, Self.jira) } == "Off. It does not run until you turn it on.")
        #expect(line { ($0.isArchived, $0.stop) = (true, Self.jira) } == "Stopped, because this workspace is archived.")
    }

    @Test("A routine with one time says whether it is over")
    func onceLine() {
        func once(_ change: (inout RoutineStateLine) -> Void) -> String {
            line {
                ($0.isOnce, $0.when, $0.next) = (true, "On Friday, January 1 at 8:00", nil)
                change(&$0)
            }
        }
        #expect(once { _ in } == "On Friday, January 1 at 8:00. It ran, and it does not run again.")
        #expect(once { $0.isOn = false } == "On Friday, January 1 at 8:00. It ran, and it does not run again.")
        #expect(once { ($0.isOn, $0.stop) = (false, Self.jira) }
            == "On Friday, January 1 at 8:00. The last run stopped, because Jira does not work.")
        #expect(once { ($0.isOn, $0.hasRun) = (false, false) }
            == "On Friday, January 1 at 8:00. This time has passed. Choose another one.")
        #expect(once { ($0.hasRun, $0.next) = (false, "on Friday, January 1 at 8:00") }
            == "On Friday, January 1 at 8:00. It runs once.")
    }

    // MARK: Stopped or not

    private func stop(
        _ last: RoutineRun.State = .failed, notice: CapabilityAttentionModel.TaskNotice,
        broken: [CapabilityProblem]? = nil, change: (inout CapabilityStop) -> Void = { _ in }
    ) -> RoutineStop? {
        var stop = CapabilityStop(reason: .resourcesMissing, runID: nil, date: .distantPast, workspaceID: nil)
        change(&stop)
        return RoutineStop(last: last, stop: stop, notice: notice, broken: broken)
    }

    @Test("Only a last run that a broken capability ended stops a routine")
    func stopped() {
        let problem = Fixture.problem()
        #expect(stop(notice: .problem(problem)) == Self.jira)
        #expect(stop(notice: .unclear)?.notice == .openCapabilities)
        #expect(stop(notice: .checking(name: "Jira"))?.notice == RoutineStop.Notice.none)
        #expect(stop(notice: .works(name: "Jira")) == nil)
        #expect(stop(notice: .canTryAgain) == nil)
        for state in [RoutineRun.State.waiting, .running, .finished, .needsPerson, .cancelled] {
            #expect(stop(state, notice: .problem(problem)) == nil, "\(state)")
        }
        #expect(stop(notice: .problem(problem)) { $0.isRepaired = true } == nil)
        #expect(stop(notice: .problem(problem)) { $0.hasNewKey = true } == nil)
    }

    @Test("A stop that nobody follows counts only while its capability is broken")
    func stopOutsideTheModel() {
        let problem = Fixture.problem()
        let other = Fixture.problem("GitHub", need: .signIn, repairID: "sign-in:gh")
        #expect(stop(notice: .problem(problem), broken: [other, problem]) != nil)
        #expect(stop(notice: .problem(problem), broken: [other]) == nil)
        #expect(stop(notice: .problem(problem), broken: []) == nil)
    }

    @Test("The row names what the routine needs", arguments: [
        (CapabilityNeed.key, "Stopped: Jira needs a key"), (.signIn, "Stopped: Jira needs sign-in"),
        (.setup, "Stopped: Jira needs setup"), (.keyUnreadable, "Stopped: ASTRA cannot read the key for Jira")
    ])
    func stopWords(need: CapabilityNeed, words: String) {
        #expect(RoutineStop(name: "Jira", need: need, notice: .none).rowText == words)
        #expect(RoutineStop(name: nil, need: nil, notice: .none).rowText == "Stopped: a capability needs you")
    }

    // MARK: The right side of a row

    private func status(
        isOn: Bool = true, stop: RoutineStop? = nil, last: RoutineRun? = nil, ranBefore: Date? = nil
    ) -> RoutineRowStatus {
        RoutineRowStatus(isOn: isOn, stop: stop, last: last, ranBefore: ranBefore, past: { _ in "Today at 8:00" })
    }

    @Test("A row says how the last run ended, with its answer in the tooltip")
    func rowStatus() {
        #expect(status().text == "Has not run yet")
        #expect(status().symbolName == nil)
        #expect(status(ranBefore: .distantPast).text == "Today at 8:00")

        let finished = status(last: Fixture.run(.finished, answer: "Two requests wait."))
        #expect(finished.text == "Today at 8:00")
        #expect(finished.symbolName == "checkmark.circle")
        #expect(finished.help == "Two requests wait.")
        #expect(!finished.needsPerson)

        #expect(status(last: Fixture.run(.running)).text == "Running")
        #expect(status(last: Fixture.run(.waiting)).text == "Waiting")
        let question = status(last: Fixture.run(.needsPerson))
        #expect(question.text == "Needs you")
        #expect(question.needsPerson)
    }

    @Test("A stopped routine says so only while it is on")
    func stoppedRow() {
        let failed = Fixture.run(.failed)
        let on = status(stop: Self.jira, last: failed)
        #expect(on.text == "Stopped: Jira needs a key")
        #expect(on.help == "The last run stopped, because Jira does not work.")
        #expect(on.needsPerson)
        let off = status(isOn: false, stop: Self.jira, last: failed)
        #expect(off.text == "Today at 8:00")
        #expect(off.help == "It stopped, because Jira does not work.")
        #expect(!off.needsPerson)
    }

    @Test("The line of a run has its answer, or says why there is none")
    func runSentences() {
        #expect(RoutineRunLook.sentence(of: Fixture.run(.running)) == "Working on it.")
        #expect(RoutineRunLook.sentence(of: Fixture.run(.needsPerson)) == "It needs you.")
        #expect(RoutineRunLook.sentence(of: Fixture.run(.finished, answer: "Done.")) == "Done.")
        for state in [RoutineRun.State.waiting, .finished, .failed, .cancelled] {
            #expect(!RoutineRunLook.sentence(of: Fixture.run(state)).isEmpty, "\(state)")
        }
        #expect(RoutineRunLook.sentence(of: Fixture.run(.failed), stop: Self.jira)
            == "It stopped, because Jira does not work.")
    }

    // MARK: Times

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func date(day: Int, hour: Int) throws -> Date {
        try #require(calendar.date(from: DateComponents(year: 2030, month: 3, day: day, hour: hour)))
    }

    @Test("\"Once\" starts with a time to come")
    func once() throws {
        var timing = RoutineTiming()
        timing.day = .distantPast
        let early = timing.changed(to: .once, now: try Self.date(day: 5, hour: 7), calendar: Self.calendar)
        #expect(Self.calendar.component(.day, from: early.day) == 5)
        let late = timing.changed(to: .once, now: try Self.date(day: 5, hour: 9), calendar: Self.calendar)
        #expect(Self.calendar.component(.day, from: late.day) == 6)
        #expect(!late.hasPassed(now: try Self.date(day: 5, hour: 9), calendar: Self.calendar))
        #expect(late.hasPassed(now: try Self.date(day: 6, hour: 9), calendar: Self.calendar))
        // The day that somebody chose stays.
        #expect(late.changed(to: .once, now: try Self.date(day: 8, hour: 9), calendar: Self.calendar) == late)
        #expect(!timing.hasPassed(now: .distantFuture, calendar: Self.calendar))
    }

    @Test("A value that was set elsewhere stays in its menu")
    func otherValues() {
        var timing = RoutineTiming()
        #expect(timing.intervalChoices == RoutineTiming.intervals)
        timing.interval = 7_200
        #expect(timing.intervalChoices.contains(7_200))
        #expect(timing.intervalChoices == timing.intervalChoices.sorted())
        let presets = TaskExecutionDefaults.budgetPresets
        #expect(RoutineAdvancedPart.budgets(with: presets[0]) == presets)
        #expect(RoutineAdvancedPart.budgets(with: 12_345).contains(12_345))
        #expect(RoutinePageText.tokenLimit(0) == "No limit")
        #expect(RoutinePageText.tokenLimit(50_000, locale: Locale(identifier: "en_US")) == "50,000")
    }

    @Test("A routine can be saved with a request and a time to come")
    func canSave() throws {
        let now = try Self.date(day: 5, hour: 12)
        var draft = RoutineDraft()
        #expect(!RoutineNewPage.canSave(draft, now: now))
        #expect(RoutineNewPage.note(of: draft, now: now, next: { _ in "tomorrow" }) == nil)
        draft.request = "List the requests."
        #expect(RoutineNewPage.canSave(draft, now: now))
        draft.timing.every = .once
        draft.timing.day = now.addingTimeInterval(-3 * 86_400)
        #expect(!RoutineNewPage.canSave(draft, now: now))
        #expect(RoutineNewPage.note(of: draft, now: now, next: { _ in "" }) == RoutinePageText.timeHasPassed)
    }

    // MARK: Words

    @Test("The words are sentences without contractions")
    func sentences() {
        let sentences = [
            RoutinePageText.newDetail, RoutinePageText.repeatDetail("X"), RoutinePageText.firstRun("tomorrow at 8:00"),
            RoutinePageText.timeHasPassed, RoutinePageText.nextRunUsesIt, RoutinePageText.knowsLostConversation,
            RoutinePageText.noRuns, RoutinePageText.whenDetail, RoutinePageText.foldersDetail,
            RoutinePageText.removeEffect, RoutinePageText.stopDetail, RoutinePageText.otherModelDetail
        ] + RoutinePageText.examples
        for sentence in sentences {
            #expect(sentence.hasSuffix("."), "\(sentence)")
            #expect(!sentence.contains("'") && !sentence.contains("’"), "\(sentence)")
        }
        #expect(RoutinePageText.removeQuestion("Morning check") == "Remove Morning check?")
        #expect(RoutinePageText.stopDetail == "Its runs fail until you repair it.")
    }

    @Test("The skills of a routine are named, and one that is gone is counted")
    @MainActor
    func chosenSkills() {
        func text(_ ids: [String]) -> String {
            RoutineChosenSkillsRow.text(ids, offered: ["a": "Style guide", "b": "Release notes", "c": "Not chosen"])
        }
        #expect(text(["a", "b"]) == "Release notes, Style guide")
        #expect(text(["a", "x"]) == "Style guide and 1 that is not here any more")
        #expect(text(["a", "x", "y"]) == "Style guide and 2 that are not here any more")
        #expect(text(["x"]) == "1 skill that is not here any more")
        #expect(text(["x", "y"]) == "2 skills that are not here any more")
    }

    @Test("A routine that repeats a task calls it this task")
    func answers() {
        #expect(RoutinePageText.choice(.sameTask, repeatsTask: false) == "The same task")
        #expect(RoutinePageText.choice(.sameTask, repeatsTask: true) == "This task")
        #expect(RoutinePageText.choice(.newTaskEachTime, repeatsTask: true) == "A new task each time")
        #expect(RoutinePageText.title(repeats: true) == "Repeat this task")
        #expect(RoutinePageText.title(repeats: false) == "New routine")
    }
}
