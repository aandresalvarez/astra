import Foundation

/// Why what the agent asks of its page has to wait.
enum TaskPageHold: Equatable, Sendable {
    /// The person took the page over.
    case person
    /// The page asks for a sign-in.
    case signIn

    /// What the agent reads. `ShelfBrowserPagePrompt` explains it before.
    var errorCode: String {
        switch self {
        case .person: "person_has_control"
        case .signIn: "sign_in_needed"
        }
    }

    var message: String {
        switch self {
        case .person:
            "The person is using this page now. Do not try again and do not work around it. End your turn with one sentence that says you wait for the page. ASTRA continues the task when the person gives it back."
        case .signIn:
            "The page asks the person to sign in. Do not try again and do not work around it. End your turn with one sentence that says you wait for the sign-in. ASTRA continues the task when the person is done."
        }
    }

    var answer: [String: Any] { ["ok": false, "error": errorCode, "message": message] }
}

/// The other answers that only a page gives.
enum TaskPageAnswers {
    static let pageGone = "page_gone"
    /// The person took the page during a command, and gave it back before the
    /// command ended.
    static let personHadControl = "person_had_control"

    /// `astra-browser` says the same when nobody answers at the address.
    static let pageGoneMessage = "This task can no longer use that page. The person closed it or made it private. Continue without it, or ask for a page."

    static let partIsDone = "Your last command stopped while it ran, and a part of it can be done already. Look at the page before you go on, and do not undo what is there."

    static var gone: BrowserBridgeResponse {
        .json(["ok": false, "error": pageGone, "message": pageGoneMessage], statusCode: 409)
    }

    /// For an agent that did not ask, or that changed the page from a script.
    static var needsApproval: BrowserBridgeResponse {
        .json([
            "ok": false, "error": "page_change_needs_approval",
            "message": "Nothing was changed. The person has to approve this change of the page first. Make it with the `browser` tool of astra_browser, and ASTRA asks the person. Without that tool, run `astra-browser` alone in the shell, with every value written out and not from a variable, a file or a script. Do not try another way."
        ], statusCode: 403)
    }

    static func held(_ hold: TaskPageHold) -> BrowserBridgeResponse { .json(hold.answer, statusCode: 409) }

    /// `health` does not wait, so while the person has the page it must not say
    /// where they are.
    static func health(while hold: TaskPageHold) -> BrowserBridgeResponse {
        .json(["ok": true, "bridgeEnabled": true, "waitsFor": hold.errorCode, "message": hold.message])
    }

    /// For a command that ran when the person took the page over. What it
    /// answered stays here, because the page may have shown it to the person.
    /// Only the names of its steps go on, so that the agent knows what is done.
    static func takenOver(_ response: BrowserBridgeResponse, isGivenBack: Bool) -> BrowserBridgeResponse {
        var answer = partDone(isGivenBack
            ? ["ok": false, "error": personHadControl, "message": "The person used this page and gave it back."]
            : TaskPageHold.person.answer)
        let steps = (object(of: response)?["results"] as? [[String: Any]] ?? []).map { step in
            step.filter { ["action", "ok"].contains($0.key) }
        }
        if !steps.isEmpty { answer["results"] = steps }
        return .json(answer, statusCode: 409)
    }

    /// For a command that ended where the page asks for a sign-in. The agent may
    /// ask nothing more, so this answer has to say it.
    static func adding(_ hold: TaskPageHold, to response: BrowserBridgeResponse) -> BrowserBridgeResponse {
        guard let answer = object(of: response), answer["error"] as? String != hold.errorCode else { return response }
        var next = adding(hold.message, to: answer)
        next["waitsFor"] = hold.errorCode
        return .json(next, statusCode: response.statusCode)
    }

    /// The answer of a command that stopped after it wrote something.
    static func partDone(_ held: [String: Any]) -> [String: Any] { adding(partIsDone, to: held) }

    /// Whether a step ended because the page is not for the command now. Then
    /// the command writes nothing more, also not to put something back.
    static func stops(_ step: [String: Any]) -> Bool {
        guard let error = step["error"] as? String else { return false }
        return [pageGone, personHadControl, TaskPageHold.person.errorCode, TaskPageHold.signIn.errorCode].contains(error)
    }

    private static func adding(_ message: String, to answer: [String: Any]) -> [String: Any] {
        let messages = [answer["message"] as? String, message].compactMap { $0 }
        return answer.merging(["message": messages.joined(separator: " ")]) { $1 }
    }

    private static func object(of response: BrowserBridgeResponse) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
    }
}
