import Foundation

/// The words of the pages of routines.
enum RoutinePageText {
    // The list.
    static let examplesTitle = "What a routine can do"
    static let examplesDetail = "Examples of requests"
    static let examples = [
        "Every morning, list the pull requests that wait for my review.",
        "Every Monday, summarize the deliveries of the last week.",
        "Every few hours, find the tickets that nobody has answered."
    ]
    static let hasNotRun = "Has not run yet"
    static func switchHelp(isOn: Bool) -> String { isOn ? "Turn off" : "Turn on" }

    // A new routine.
    static let newTitle = "New routine"
    static let newDetail = "Write it once, as you write a task. ASTRA starts it for you."
    static let repeatTitle = "Repeat this task"
    static func repeatDetail(_ task: String) -> String {
        "It starts from “\(task)”, with its agent and model, and it knows what you talked about there."
    }
    static func title(repeats: Bool) -> String { repeats ? repeatTitle : newTitle }
    static let newHint = "For example: List the pull requests that wait for my review."
    static let nameHint = "For example: Morning check"
    static let save = "Save routine"
    static func firstRun(_ next: String) -> String { "It runs for the first time \(next)." }
    static let timeHasPassed = "This time has passed. Choose another one."

    // A capability stops its runs. The clock goes on.
    static let stopTitle = "A capability of this routine needs you"
    static let stopDetail = "Its runs fail until you repair it."

    // What it does.
    static let request = "What to do each time"
    static let requestHint = "What ASTRA does each time"
    static let nextRunUsesIt = "The next run uses it."
    static let knowsConversation = "It also knows what you talked about in"
    static let knowsLostConversation = "It also knows what you talked about in the task that it comes from."

    // Its runs.
    static let runs = "Last runs"
    static func runsDetail(_ answers: RoutineAnswers) -> String {
        switch answers {
        case .sameTask: "Each one adds its answer to the same task"
        case .newTaskEachTime: "Each one starts its own task"
        }
    }
    static let noRuns = "It has not run yet."

    // How it runs.
    static let howItRuns = "How it runs"
    static let whenDetail = "ASTRA must be open. A late run starts when you open it."
    static func answersDetail(_ answers: RoutineAnswers, repeatsTask: Bool) -> String {
        switch answers {
        case .sameTask where repeatsTask: "This task grows. You can reply in it."
        case .sameTask: "One task that grows. You can reply in it."
        case .newTaskEachTime: "A new task on the board for each run"
        }
    }
    static func choice(_ answers: RoutineAnswers, repeatsTask: Bool) -> String {
        switch answers {
        case .sameTask: repeatsTask ? "This task" : "The same task"
        case .newTaskEachTime: "A new task each time"
        }
    }
    /// A routine with an agent of its own never got the skills that a person
    /// wrote for the workspace (`TaskScheduler`), and this says so.
    static func canUseDetail(withWrittenSkills: Bool) -> String {
        withWrittenSkills
            ? "What is on in this workspace, as any other task"
            : "What is on in this workspace, without the skills written for it"
    }
    static let nothingIsOn = "Nothing is on"
    static let chosenSkillsDetail = "The skills that were chosen for it"
    static let useSkillsOfWorkspace = "Use what is on in the workspace"
    /// `missing` counts the ones that its runs do not get: they were removed, or
    /// turned off.
    static func chosenSkills(_ names: [String], missing: Int) -> String {
        let listed = names.joined(separator: ", ")
        guard missing > 0 else { return listed }
        let verb = missing == 1 ? "is" : "are"
        if names.isEmpty { return "\(missing == 1 ? "1 skill" : "\(missing) skills") that \(verb) not here any more" }
        return "\(listed) and \(missing) that \(verb) not here any more"
    }
    static let nameDetail = "How you find it in the list"

    // Advanced.
    static let advanced = "Advanced"
    static let advancedDetail = "Most people leave this as it is"
    static let agent = "Agent and model"
    static let asInNewTasks = "As in new tasks"
    static let otherModel = "Other model…"
    static func otherModelTitle(_ agent: String) -> String { "Another model for \(agent)" }
    static let otherModelDetail = "Type the ID of the model, as its provider writes it."
    static let modelID = "Model ID"
    static let useModel = "Use this model"
    static let tokens = "Most tokens in one run"
    static let tokensDetail = "The run stops when it uses them"
    static let noLimit = "No limit"
    static let folders = "Folders"
    static let foldersDetail = "The folders of this workspace. Add one only for this routine."
    static let notes = "Notes"
    static let notesDetail = "Each run reads them with the request"
    static let notesHint = "For example: The team reads this on Mondays."

    static func tokenLimit(_ tokens: Int, locale: Locale = .current) -> String {
        tokens <= 0 ? noLimit : tokens.formatted(.number.locale(locale))
    }

    // Removal.
    static let remove = "Remove this routine"
    static func removeQuestion(_ name: String) -> String { "Remove \(name)?" }
    static let removeEffect = "Its tasks stay on the board."

    static func notSaved(_ error: Error) -> String { "The change was not saved. \(error.localizedDescription)" }
    static func nameNotSaved(_ name: String, _ reason: String) -> String { "The name of \(name) was not saved. \(reason)" }
    static func notesNotSaved(_ reason: String) -> String { "The notes were not saved. \(reason)" }
    static func notStarted(_ reason: String) -> String {
        reason.isEmpty ? "The routine did not start." : "The routine did not start. \(reason)"
    }
}
