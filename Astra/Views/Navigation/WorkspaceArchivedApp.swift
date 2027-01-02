import SwiftUI

/// The page of an app in an archived workspace: what the app is and what it
/// saved can be read, and nothing in it can be used.
enum WorkspaceArchivedApp {
    static let automationLine = "Does not run while the workspace is archived."

    static func line(hasSavedData: Bool) -> String {
        let use = "Restore this workspace to use this app."
        return hasSavedData ? "\(use) You can still see what it saved." : use
    }

    /// A page that asks its workspace for data gets no answer while the
    /// workspace is archived, and would show an error in its own words. A page
    /// that needs nothing from the workspace works as before.
    static func hidesPage(of manifest: WorkspaceAppManifest?, isArchived: Bool) -> Bool {
        guard isArchived, let manifest,
              let html = manifest.html?.trimmingCharacters(in: .whitespacesAndNewlines), !html.isEmpty
        else { return false }
        return WorkspaceAppDataBridge.isBridgeEligible(manifest)
    }

    /// No pencil and no trash beside a saved row.
    static func rowActions(_ actions: WorkspaceAppStorageRowActionsPresentation) -> WorkspaceAppStorageRowActionsPresentation {
        WorkspaceAppStorageRowActionsPresentation(tableName: actions.tableName, primaryKey: actions.primaryKey)
    }
}

/// The one line that says why the app does nothing now.
struct WorkspaceArchivedAppLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
