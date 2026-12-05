import Foundation
import Testing

/// A task does not list its events (schema V22), so SwiftData does not delete
/// them with it, and an event left without its task is a fatal error for the
/// next rule that reads the event's owner. `TaskEventOwnership.delete(_:in:)`
/// removes the events first, for a task and for a workspace's tasks.
///
/// A save applies the same rule again through a notification, but that is the
/// second line: the notification has not been posted reliably on every system
/// ASTRA supports. App code that deletes a task or a workspace goes through
/// the owner.
///
/// The check reads source text, not types: it sees `.delete(` given a name
/// that reads as a task, a draft or a workspace. A task deleted under another
/// name is not seen.
@Suite("A task or a workspace is deleted through the events' owner")
struct TaskDeletionOwnerFitnessTests {
    static let owner = "Astra/Models/TaskEventOwnership.swift"

    @Test("No app code hands a task or a workspace straight to a model context's delete")
    func deletionsGoThroughTheOwner() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Astra")
        var found: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let relative = String(file.path.dropFirst(root.path.count + 1))
            guard relative != Self.owner else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains(".delete(") else { continue }
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where Self.deletesATaskOrWorkspace(String(line)) {
                found.append("\(relative):\(index + 1)")
            }
        }
        #expect(found.isEmpty, """
            These lines delete a task or a workspace without deleting its events first: \(found.sorted()). \
            Use `TaskEventOwnership.delete(_:in:)`.
            """)
    }

    @Test("The check tells a task or a workspace from other rows")
    func checkRecognizesNames() {
        for line in [
            "modelContext.delete(task)",
            "context.delete(nextTask)",
            "modelContext?.delete( draft )",
            "for task in tasks { modelContext.delete(task) }",
            "modelContext.delete(ws)",
            "modelContext.delete(existingWorkspace)",
            "modelContext.delete(workspace)"
        ] {
            #expect(Self.deletesATaskOrWorkspace(line), "\(line)")
        }
        for line in [
            "modelContext.delete(event)",
            "modelContext.delete(request)",
            "TaskEventOwnership.delete(task, in: modelContext)",
            "workspaceSelectionCoordinator.delete(workspace: ws, nextWorkspace: next)",
            "try context.delete(model: TaskEvent.self)",
            "// modelContext.delete(task) is what this used to do"
        ] {
            #expect(!Self.deletesATaskOrWorkspace(line), "\(line)")
        }
    }

    static func deletesATaskOrWorkspace(_ line: String) -> Bool {
        let code = line.components(separatedBy: "//").first ?? line
        let range = NSRange(code.startIndex..., in: code)
        return pattern.firstMatch(in: code, range: range) != nil
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"\.delete\(\s*(?:[A-Za-z_][A-Za-z0-9_]*[tT]ask|task|draft|[A-Za-z_][A-Za-z0-9_]*[wW]orkspace|workspace|ws)\s*\)"#
    )
}
