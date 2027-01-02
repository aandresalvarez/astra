import AppKit
import Observation
import SwiftUI
import ASTRACore
import ASTRAModels

/// One change at a time, and what the page says when it did not work.
///
/// It holds no switch: a switch shows what is stored, so after a change the
/// page reads that again, and after a failure there is nothing to put back.
@MainActor
@Observable
final class WorkspaceCapabilityChanges {
    struct Message: Equatable {
        let text: String
        /// False when the change may be saved. The person then finishes it, and
        /// does not press the switch again.
        let isFailure: Bool
        /// The change that has to be finished.
        var operation: UUID?
        /// An earlier change stopped this one.
        var isBlocked = false
    }

    enum Outcome: Equatable {
        case saved
        case failed(Message)
        /// Another change was being saved.
        case ignored
    }

    /// Of the row with that ID.
    private(set) var messages: [String: Message] = [:]

    @ObservationIgnored private var isSaving = false
    @ObservationIgnored private var lastEnd: TimeInterval = -.infinity
    @ObservationIgnored private let now: () -> TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

    /// Runs `save`, then `show`, which reads what is stored, whatever came out.
    ///
    /// `pressedAt` is when the person pressed. The second press of a double
    /// click waits while the first one is saved; it would then turn the switch
    /// back, so a press from before the end of a save counts for nothing.
    @discardableResult
    func run(
        _ row: String, pressedAt: TimeInterval? = nil,
        describe: @MainActor (Error) -> Message = WorkspaceCapabilityChanges.describe,
        save: () throws -> Void, show: () -> Void
    ) -> Outcome {
        guard !isSaving, !isLeftOver(pressedAt) else { return .ignored }
        isSaving = true
        messages[row] = nil
        var message: Message?
        do { try save() } catch { message = describe(error) }
        show()
        if let message { messages[row] = message }
        isSaving = false
        lastEnd = now()
        return message.map(Outcome.failed) ?? .saved
    }

    func forget(_ row: String) { messages[row] = nil }

    /// Takes away what is no longer true when earlier changes are finished. A
    /// change to files has no name here, so while one waits nothing goes.
    func forgetFinished(waiting: [UUID], filesWait: Bool) {
        guard !filesWait else { return }
        let left = messages.filter { _, message in
            if message.isBlocked { return !waiting.isEmpty }
            guard !message.isFailure else { return true }
            return message.operation.map(waiting.contains) ?? !waiting.isEmpty
        }
        if left != messages { messages = left }
    }

    /// Only a press that waited comes right after a save. VoiceOver presses
    /// without an event, and the app then still has an old one.
    private func isLeftOver(_ pressedAt: TimeInterval?) -> Bool {
        guard let pressedAt else { return false }
        return pressedAt < lastEnd && now() - lastEnd < 0.5
    }

    static func describe(_ error: Error) -> Message {
        let text = CapabilityCatalogActionService.message(for: error)
        return Message(
            text: text, isFailure: !CapabilityCatalogActionService.mayBeSaved(error),
            operation: (error as? PluginOperationProblem)?.operationID
                ?? (error as? CapabilityActivationDisabler.Problem)?.operationID,
            isBlocked: text == CapabilityConnectionError.finishFirst.localizedDescription
        )
    }

    static var currentPress: TimeInterval? { NSApp?.currentEvent?.timestamp }
}

/// What the page can change, so a test can say how each one ends.
@MainActor
struct WorkspaceCapabilityWriter {
    var setConnection: (_ connection: UUID, _ on: Bool, PluginPackage, Workspace) throws -> Void
    var setCapability: (PluginPackage, _ on: Bool, Workspace) throws -> Void
    var setOwn: (CapabilityOwnKind, UUID, _ on: Bool, Workspace) throws -> Void
    var makeDefault: (_ connection: UUID, PluginPackage, Workspace) throws -> Void
    var setProjects: (_ projects: String, _ connection: UUID, PluginPackage, Workspace) throws -> Void
    var update: (PluginPackage) throws -> Void
}
