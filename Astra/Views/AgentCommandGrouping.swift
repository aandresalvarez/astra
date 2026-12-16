import Foundation

extension TaskConversationItem {
    /// An Auto run records every shell command it could not name as an
    /// action, and a long run records hundreds. Adjacent ones read as one line
    /// with a count; a named action, a message or a run's answer between them
    /// starts the next line.
    static func groupingAgentCommands(_ items: [TaskConversationItem]) -> [TaskConversationItem] {
        var output: [TaskConversationItem] = []
        var pending: [ExternalActionRecord] = []
        func flush() {
            if let activity = AgentCommandActivity(records: pending, after: output.last?.id) {
                output.append(.agentCommands(activity))
            }
            pending.removeAll(keepingCapacity: true)
        }
        for item in items {
            if case .externalAction(let record) = item, record.observedCommand != nil {
                pending.append(record)
                continue
            }
            flush()
            output.append(item)
        }
        flush()
        return output
    }
}
