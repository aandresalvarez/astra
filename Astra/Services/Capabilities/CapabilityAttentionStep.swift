import Foundation

/// Where the repair of one problem is. The same problem shows the same step in
/// every place and every window.
enum CapabilityRepairStep: Equatable, Sendable {
    /// What is wrong, and the button.
    case ask
    /// The command, the page or the key, before anything happens.
    case confirm
    /// - Parameter isCopied: ASTRA may not control Terminal, so the person has
    ///   to paste the command.
    case checking(isCopied: Bool)
    case failed(CapabilityRepairFailure)
    /// - Parameter unchecked: for a key that is saved, and that nobody could
    ///   check: why, in one sentence. Nil when it was seen to work.
    case done(unchecked: String?)

    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

    var isDone: Bool {
        if case .done = self { return true }
        return false
    }
}

enum CapabilityRepairFailure: Equatable, Sendable {
    /// The check never passed: the person did not finish, or it did not help.
    case stillBroken
    /// The program that repairs it is not there, or cannot be trusted.
    case notStarted
    case keyRefused
    /// A sentence for the person. It never has a key in it.
    case notSaved(String)
}
