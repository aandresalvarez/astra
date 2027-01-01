import ASTRAModels

extension Workspace {
    /// Whether a list may offer the workspace for work: it is there and it is
    /// not archived. A deleted row answers no without being read.
    var isInUse: Bool { isLive && !isArchived }

    /// The name inside a sentence, where the mark of a list has no place.
    var nameInSentence: String { Self.nameInSentence(name, isArchived: isArchived) }

    static func nameInSentence(_ name: String, isArchived: Bool) -> String {
        isArchived ? "\(name) (archived)" : name
    }
}
