import Foundation

/// Interrupted plugin and source changes are journaled against the store they
/// were saved to (`PersistentStoreIdentity`). A store that replaces it can't
/// finish them, and their startup recovery would then block every launch, so
/// ASTRA doesn't replace a store by itself while any is pending.
enum PluginOperationJournals {
    /// True when any is pending, or when a journal folder can't be listed.
    static func hasPending(
        library: CapabilityLibrary = CapabilityLibrary(),
        approvals: CapabilityApprovalStore = CapabilityApprovalStore(),
        sources: PluginSourceStore = PluginSourceStore(),
        fileManager: FileManager = .default
    ) -> Bool {
        let fileChanges = (try? PluginFileOperationJournal(library: library, approvals: approvals).pendingIDs())
            .map { !$0.isEmpty } ?? true
        let intents = PluginSourceOperationJournal.directory(in: sources)
        guard fileManager.fileExists(atPath: intents.path) else { return fileChanges }
        let sourceChanges = (try? fileManager.contentsOfDirectory(at: intents, includingPropertiesForKeys: nil))
            .map { $0.contains { $0.pathExtension == "json" } } ?? true
        return fileChanges || sourceChanges
    }
}
