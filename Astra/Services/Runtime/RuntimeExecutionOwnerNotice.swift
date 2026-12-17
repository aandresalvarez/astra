import Foundation

/// The notes `RuntimeExecutionOwner` writes into a task's conversation.
enum RuntimeExecutionOwnerNotice {
    /// The run ended and the task accepts a new instruction, but nothing
    /// proved its tools stopped, so its reservation stays.
    static let endedWithReservation = "ASTRA could not confirm that this run's tools stopped, so it keeps this task's resources reserved and will not recover it automatically. You can send a new instruction."

    /// The same state as builds up to 0.1.37 worded it. Stored in existing
    /// tasks; the conversation shows `endedWithReservation` in its place.
    static let legacyEndedWithReservation = "This execution ended. You can send a new instruction in this task. Your work and history are preserved. Earlier tool effects remain unverified, so ASTRA keeps this task's resource reservations; automatic recovery stays blocked."
}
