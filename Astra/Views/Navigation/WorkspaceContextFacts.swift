import Foundation

/// A remembered fact that someone is writing or changing.
struct WorkspaceContextFactEdit: Equatable {
    /// Where the fact was when it was opened. Nil for a new one.
    let index: Int?
    let original: String
    var text: String

    static let new = WorkspaceContextFactEdit(index: nil, original: "", text: "")

    init(index: Int?, original: String, text: String) {
        self.index = index
        self.original = original
        self.text = text
    }

    init(opening fact: String, at index: Int) {
        self.init(index: index, original: fact, text: fact)
    }

    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSave: Bool { !trimmedText.isEmpty }
    var isChanged: Bool { trimmedText != original.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Changes to the list of facts. The list can change while a fact is open (a
/// task's `/remember`, another window), so a fact is found by what it said and
/// not only by its place.
enum WorkspaceContextFacts {
    static func saving(_ edit: WorkspaceContextFactEdit, in facts: [String]) -> [String] {
        guard edit.canSave else { return facts }
        var facts = facts
        if let index = position(of: edit.original, near: edit.index, in: facts) {
            facts[index] = edit.trimmedText
        } else {
            // New, or removed somewhere else meanwhile: what was written stays.
            facts.append(edit.trimmedText)
        }
        return facts
    }

    static func removing(_ fact: String, at index: Int, from facts: [String]) -> [String] {
        guard let index = position(of: fact, near: index, in: facts) else { return facts }
        var facts = facts
        facts.remove(at: index)
        return facts
    }

    private static func position(of fact: String, near index: Int?, in facts: [String]) -> Int? {
        guard let index else { return nil }
        if facts.indices.contains(index), facts[index] == fact { return index }
        return facts.firstIndex(of: fact)
    }
}
