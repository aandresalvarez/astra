import Foundation
import SwiftData

/// Must run before plugin migrations, built-in sync or runtime admission.
/// Only file restoration failures block launch; an offline workspace mirror
/// stays retryable while the already-committed definition remains usable.
@MainActor
enum PluginFileOperationStartup {
    static func blocker(
        modelContext: ModelContext,
        library: CapabilityLibrary = CapabilityLibrary(),
        approvals: CapabilityApprovalStore = CapabilityApprovalStore()
    ) -> PersistentStoreRecoveryBlocker? {
        let recovery = PluginFileOperationRecovery(journal: PluginFileOperationJournal(library: library, approvals: approvals))
        let result = recovery.resumePending(modelContext: modelContext, completesMirrors: false)
        guard result.deferred > 0 else { return nil }
        return PersistentStoreRecoveryPolicy.pluginRecoveryBlocker(
            message: "ASTRA couldn't safely restore an interrupted plugin change. Its recovery files were kept. Restore access to this app channel's plugin folders and try again.",
            technicalDetail: PersistentStoreRecoveryPolicy.detail(
                reason: "plugin_file_operations_pending", ["count": String(result.deferred)]),
            channel: AppBuildInfo.current.channelRawValue)
    }
}
