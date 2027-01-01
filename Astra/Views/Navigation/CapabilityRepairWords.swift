import SwiftUI

/// Where a notice is.
enum CapabilityRepairPlace: Equatable, Sendable {
    /// Above the composer of a workspace.
    case composer
    /// Above the composer of a task that stopped.
    /// - Parameter isStarted: false when no run of the task ever began.
    case task(isStarted: Bool)
    /// In a list, in the place of the row.
    case row
}

/// Every word of the notice, by the step it is in.
struct CapabilityRepairWords: Equatable {
    var title: String
    var detail: String
    /// The one button. Nil while there is nothing to press but Cancel, and in
    /// the step that has its own buttons.
    var button: String?

    init(_ title: String, _ detail: String, button: String? = nil) {
        self.title = title
        self.detail = detail
        self.button = button
    }

    init(problem: CapabilityProblem, step: CapabilityRepairStep, place: CapabilityRepairPlace) {
        switch step {
        case .ask: self = Self.ask(problem, place)
        case .confirm: self = Self.confirm(problem)
        case .checking(let isCopied): self = Self.checking(problem, isCopied: isCopied)
        case .failed(let failure): self = Self.failed(problem, failure)
        case .done(let unchecked):
            let next = place.isTask ? "Resume to continue this task." : "Tasks can use it now."
            self = unchecked.map { Self("The new key for \(problem.name) is saved", $0) }
                ?? Self("\(problem.name) works again", next)
        }
    }

    // MARK: Steps

    private static func ask(_ problem: CapabilityProblem, _ place: CapabilityRepairPlace) -> Self {
        let isRow = place == .row
        let effect = switch place {
        case .composer, .row: "Tasks that use it cannot run."
        case .task(let isStarted): isStarted ? "This task stopped here." : "This task did not start."
        }
        let title: String
        let row: String
        let button: String
        switch problem.need {
        case .signIn:
            title = "\(problem.capabilityName) needs you to sign in"
            row = "Needs you to sign in. The sign-in is the same for every workspace on this Mac."
            button = "Sign in"
        case .key:
            title = "\(problem.capabilityName) needs a new key for \(problem.name)"
            row = "Its key does not work. One new key repairs it in every workspace."
            button = "Add key"
        case .keyUnreadable:
            title = "ASTRA cannot read the key for \(problem.name)"
            row = "ASTRA cannot read its key. Unlock your Keychain, then check again."
            button = "Check again"
        case .program:
            title = "\(problem.capabilityName) needs \(problem.subject)"
            row = "\(problem.subject) is not installed on this Mac."
            button = problem.canRun ? "Install" : "Check again"
        case .access:
            title = "\(problem.capabilityName) has no access to this repository"
            row = "Your account has no access to the repository of this workspace yet."
            button = "Repair access"
        case .setup:
            title = "\(problem.capabilityName) is not ready"
            row = problem.guidance.isEmpty ? "\(problem.subject) did not pass its check." : problem.guidance
            button = "Check again"
        }
        guard !isRow else { return Self(problem.name, row, button: button) }
        // Without a button that repairs it, the person needs to know what to do.
        let advice = switch problem.need {
        case .keyUnreadable: "Unlock your Keychain, then check again."
        case .program where !problem.canRun, .setup: problem.guidance
        default: ""
        }
        return Self(title, advice.isEmpty ? effect : "\(effect) \(advice)", button: button)
    }

    private static func confirm(_ problem: CapabilityProblem) -> Self {
        switch problem.need {
        case .key, .keyUnreadable:
            return Self("Add a new key for \(problem.name)", "It is saved in your Keychain, for every workspace that uses it.")
        case .program:
            return problem.repair?.executionCommand == nil
                ? Self("Install \(problem.subject)", "ASTRA opens this page in your browser.")
                : Self("Install \(problem.subject)", "ASTRA runs this command in Terminal.")
        case .signIn, .access, .setup:
            return Self("Sign in to \(problem.capabilityName)", "ASTRA runs this command in Terminal. Your browser opens to sign in.")
        }
    }

    private static func checking(_ problem: CapabilityProblem, isCopied: Bool) -> Self {
        // ASTRA may not control Terminal. It is open, and the command is ready.
        let pasted = "The command is copied. Paste it in Terminal and press Return."
        switch problem.need {
        case .signIn:
            return Self("Waiting for the sign-in", isCopied ? pasted : "Finish in your browser. ASTRA checks every few seconds.")
        case .program where problem.canRun:
            return Self("Waiting for \(problem.subject)", isCopied ? pasted : "ASTRA checks every few seconds.")
        case .key, .keyUnreadable:
            return Self("Checking the key", "This takes a few seconds.")
        case .program, .access, .setup:
            return Self("Checking \(problem.name)", "This takes a few seconds.")
        }
    }

    private static func failed(_ problem: CapabilityProblem, _ failure: CapabilityRepairFailure) -> Self {
        switch failure {
        case .keyRefused:
            return Self("\(problem.name) did not accept the key", "Check the key, then try again.", button: "Try again")
        case .notSaved(let sentence):
            return Self("The key for \(problem.name) does not work yet", sentence, button: "Try again")
        case .notStarted:
            let detail = problem.need == .program
                ? "ASTRA could not start the installation. Install it yourself, then try again."
                : "ASTRA could not start the sign-in. Sign in yourself in Terminal, then try again."
            return Self("ASTRA could not repair \(problem.name)", detail, button: "Try again")
        case .stillBroken:
            switch problem.need {
            case .signIn:
                return Self("\(problem.capabilityName) is still signed out", "The sign-in did not finish.", button: "Try again")
            case .keyUnreadable:
                return Self("ASTRA still cannot read the key for \(problem.name)", "Enter it again to repair it.", button: "Add key")
            case .program:
                return Self("\(problem.subject) is still missing", "The installation did not finish.", button: "Try again")
            case .key, .access, .setup:
                return Self("\(problem.name) is still not ready", problem.guidance, button: "Try again")
            }
        }
    }
}

extension CapabilityRepairPlace {
    var isTask: Bool {
        if case .task = self { return true }
        return false
    }
}

extension CapabilityProblem {
    /// Whether ASTRA can start the repair: a command, or a page to open.
    var canRun: Bool { repair?.executionCommand != nil || repair?.url != nil }

    /// What the person reads before anything runs.
    var shownCommand: String? { repair?.executionCommand ?? repair?.url?.absoluteString }
}

/// The mark in front of the words.
enum CapabilityRepairMark: Equatable {
    case attention, checking, done

    init(step: CapabilityRepairStep) {
        switch step {
        case .ask, .confirm, .failed: self = .attention
        case .checking: self = .checking
        case .done: self = .done
        }
    }

    var symbolName: String {
        switch self {
        case .attention: "exclamationmark.triangle"
        case .checking: "circle.dotted"
        case .done: "checkmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .attention: Stanford.poppy
        case .checking: Stanford.lagunita
        case .done: Stanford.paloAltoGreen
        }
    }
}
