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
        let directories = [
            PluginFileOperationJournal(library: library, approvals: approvals).directory,
            PluginSourceOperationJournal.directory(in: sources)
        ]
        return directories.contains { holdsJournal($0, fileManager: fileManager) }
    }

    /// Lists the folder itself rather than asking `fileExists`, which also
    /// says no when a parent can't be searched. Only a missing folder is
    /// empty; any other failure to list it counts as pending.
    static func holdsJournal(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        do {
            return try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .contains { $0.pathExtension == "json" }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        } catch {
            return true
        }
    }
}
