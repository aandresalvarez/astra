import Foundation

/// What ASTRA says about the page of a task: under its address, in the composer
/// and in the question before it closes.
enum TaskPageWords {
    struct Strip: Equatable {
        let title: String
        let detail: String
        let button: String
        let help: String
    }

    /// Under the address of the page that the open task has.
    static func strip(_ state: TaskPageState, activity: TaskPageActivity, waitsForNextMessage: Bool) -> Strip {
        switch state {
        case .idle:
            Strip(
                title: "This task can use this page",
                detail: waitsForNextMessage ? "It can use it from your next message." : "Your other tabs stay private.",
                button: "Stop", help: makePrivate)
        case .working:
            Strip(
                title: "This task is using this page", detail: doing(activity),
                button: "Take over", help: "Pause the task here and use the page yourself")
        case .paused:
            Strip(
                title: "You have control", detail: "The task waits until you give it back.",
                button: "Give back", help: "Let the task continue on this page")
        case .signIn:
            Strip(
                title: "This page needs you to sign in", detail: "The task waits for you.",
                button: "Continue", help: "I signed in. Let the task continue")
        }
    }

    /// The same place when another task has the page, or no task is open.
    static func strip(ofOther task: String, _ state: TaskPageState) -> Strip {
        let detail = switch state {
        case .idle: "Other tasks cannot see it."
        case .working: "It is working here now."
        case .paused: "It waits until you give it back."
        case .signIn: "It waits for you to sign in."
        }
        return Strip(
            title: state == .idle ? "“\(task)” can use this page" : "“\(task)” uses this page", detail: detail,
            button: "Open task", help: "Go to the task that uses this page")
    }

    static func doing(_ activity: TaskPageActivity) -> String {
        switch activity {
        case .reading: "Reading the page."
        case .opening: "Opening a page."
        case .changing: "Working in the page."
        }
    }

    static let makePrivate = "Make this page private again"

    /// Under the choice of the engine. Chrome has one profile for all of them, so
    /// a task sees there what the person signed in to for another page.
    static func engine(_ engine: ShelfBrowserEngine) -> String {
        switch engine {
        case .embedded: "Pages of the same site share a sign-in."
        case .controlled: "All pages in this mode share their sign-ins."
        }
    }

    // MARK: In the composer

    static func offer(_ page: String) -> String { "Let this task use \(page)" }
    static let offerHelp = "The agent sees a page only when you add it"
    static let showHelp = "Show this page"

    /// Beside the name of the page.
    static func note(_ state: TaskPageState) -> String? {
        switch state {
        case .idle: nil
        case .working: "in use"
        case .paused: "you have control"
        case .signIn: "needs you"
        }
    }

    // MARK: Before a page closes

    /// `task` is nil for the task that is open. Without a run nothing goes on by
    /// itself, and the task leaves the lists that say it waits.
    static func closingTitle(_ task: String?, isRunning: Bool) -> String {
        "\(task.map { "“\($0)”" } ?? "This task") \(isRunning ? "is using" : "waits at") this page"
    }
    static func closingDetail(isRunning: Bool) -> String {
        isRunning
            ? "If you close it, the task continues without it."
            : "If you close it, the task stays where it is until you send it a message."
    }
    static func closeHelp(isRunning: Bool) -> String {
        isRunning ? "Close the page. The task continues without it" : "Close the page. The task waits for a message"
    }
    static let closePage = "Close page"
    static let keepOpen = "Keep open"

    // MARK: Before a window closes

    static func closingWindowTitle(_ pages: Int) -> String {
        pages == 1 ? "A task needs a page in this window" : "Tasks need \(pages) pages in this window"
    }
    static func closingWindowDetail(_ pages: Int) -> String {
        "If you close the window, \(pages == 1 ? "the page closes" : "the pages close") too."
    }
    static let closeWindow = "Close window"

    // MARK: In the lists

    static func waiting(_ wait: TaskPageWait) -> String {
        switch wait {
        case .signIn: "The page needs you to sign in."
        case .control: "The task waits until you give the page back."
        }
    }

    // MARK: Messages of the person to the task

    static func message(after wait: TaskPageWait) -> String {
        switch wait {
        case .signIn: "I signed in. Continue."
        case .control: "You can use the page again. Continue."
        }
    }
}

/// The name of a page for a tab, a chip or a sentence.
enum BrowserPageName {
    /// Without a page it is "New page".
    static func text(title: String, address: String) -> String {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        guard let url = URL(string: address), !address.isEmpty, address != "about:blank" else { return "New page" }
        if url.isFileURL { return url.lastPathComponent }
        return url.host() ?? address
    }

    /// In a sentence: "Let this task use the new page".
    static func inSentence(title: String, address: String) -> String {
        let text = text(title: title, address: address)
        return text == "New page" ? "the new page" : text
    }
}
