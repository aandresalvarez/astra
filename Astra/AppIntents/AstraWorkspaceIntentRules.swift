import Foundation

/// What Shortcuts and Siri may do with an archived workspace: open it, and
/// nothing else. A list that ASTRA offers leaves it out. A person who names it
/// still finds it, so that the answer can say why nothing starts there.
enum AstraWorkspaceIntentRules {
    static let archivedMessage = "This workspace is archived. Restore it in ASTRA first."

    static func offered(_ records: [AstraWorkspaceIntentRecord]) -> [AstraWorkspaceIntentRecord] {
        records.filter { !$0.isArchived }
    }

    static func offered(_ records: [AstraTaskIntentRecord]) -> [AstraTaskIntentRecord] {
        records.filter { !$0.isArchived }
    }

    /// Without a text it is the offered list. With one, the archived workspaces
    /// come after those in use.
    static func matching(_ text: String, in records: [AstraWorkspaceIntentRecord]) -> [AstraWorkspaceIntentRecord] {
        let needle = needle(text)
        guard !needle.isEmpty else { return offered(records) }
        let found = records.filter {
            $0.name.lowercased().contains(needle) || $0.primaryPath.lowercased().contains(needle)
        }
        return found.filter { !$0.isArchived } + found.filter(\.isArchived)
    }

    static func matching(_ text: String, in records: [AstraTaskIntentRecord]) -> [AstraTaskIntentRecord] {
        let needle = needle(text)
        guard !needle.isEmpty else { return offered(records) }
        let found = records.filter {
            $0.title.lowercased().contains(needle)
                || $0.workspaceName.lowercased().contains(needle)
                || $0.status.rawValue.lowercased().contains(needle)
        }
        return found.filter { !$0.isArchived } + found.filter(\.isArchived)
    }

    /// Asked when the intent runs, with fresh records: a saved shortcut can name
    /// a workspace that was archived since.
    static func requireInUse(_ workspaceID: UUID, in records: [AstraWorkspaceIntentRecord]) throws {
        if records.contains(where: { $0.id == workspaceID && $0.isArchived }) {
            throw AstraWorkspaceArchivedError()
        }
    }

    private static func needle(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

struct AstraWorkspaceArchivedError: LocalizedError, Equatable {
    var errorDescription: String? { AstraWorkspaceIntentRules.archivedMessage }
}
