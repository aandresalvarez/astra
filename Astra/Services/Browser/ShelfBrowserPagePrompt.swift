import Foundation

/// What the agent of a task is told about pages: about the one it has, or that
/// it has none.
enum ShelfBrowserPagePrompt {
    static let title = "Shelf Browser Page:"

    /// The first lines of the section of a page that the person gave.
    static let opening = """
    \(title)
    The person gave this task one page of ASTRA's browser. It may be signed in to accounts of the person. It can be off screen or empty; you can open an address in it with `navigate`.
    """

    /// Added to the safety rules of the browser.
    static let rules = """
    - This page is the only one you have. The person can have other tabs: they are private, you cannot see them, and you must not guess at them or ask for them by name. If you need another page, say what you need and why. A link that opens a new window opens in this page.
    - `\(TaskPageHold.signIn.errorCode)`: the page asks the person to sign in. Do not try again, do not look for another way in, and do not ask for a password. End your turn with one sentence that says you wait for the sign-in. ASTRA continues the task when the person is done.
    - `\(TaskPageHold.person.errorCode)`: the person is using the page. Do not try again and do not work around it. End your turn with one sentence that says you wait for the page. ASTRA continues the task when the person gives it back.
    - `\(TaskPageAnswers.personHadControl)`: the person used the page while your command ran. A part of it can be done already. Look at the page, then go on from there, and do not undo what is there.
    - The person can have to approve each change of the page first. Then ASTRA asks when you call the tool. After the approval send exactly the same command, with the same words: another one asks again. Click with `--analysis` and `--control` from `analyze` and nothing else, so that the person reads the name of the button. Change one thing at a time, and do not hide a change in a script or a file.
    - `\(TaskPageAnswers.pageGone)`: the person closed the page or made it private. Continue without it, or say that you need a page. Do not open the site in another way.
    """

    /// For a message that asks for the browser, when the task has no page.
    static let noPage = """
    Browser Pages:
    This task has no page of ASTRA's browser. Pages in the shelf are private until the person gives one to a task.
    If you need a page, ask the person to open it in the shelf and press "\(TaskPageWords.offer("…"))" above the message box, and end your turn. You can use it from their next message.
    Do not control another browser or app instead.
    """

    /// Words that ask for the page of a browser. Narrower than the words that
    /// expose a browser which is already there: "fill" or "email" alone do not
    /// need a page, and the section would only distract the agent.
    private static let words = [
        "browser", "web page", "webpage", "web site", "website", "current site", "current page", "this page",
        "current tab", "this tab", "open url", "open the url", "navigate to", "click on", "sign in to", "log in to"
    ]

    static func asksForPage(_ message: String) -> Bool {
        let text = " " + message.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ") + " "
        return words.contains { text.contains(" \($0) ") }
    }
}
