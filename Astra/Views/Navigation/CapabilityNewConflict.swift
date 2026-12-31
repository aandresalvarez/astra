import Foundation
import ASTRACore

/// What happened in another window to the capability that a page changes. The
/// typed text stays on the page, for the person to copy.
enum CapabilityNewConflict: Equatable, Sendable {
    /// The same field has another text there.
    case changed
    case removed

    var words: String {
        switch self {
        case .changed: "It was changed in another window. Copy your text, cancel, and make your change again."
        case .removed: "It was removed in another window. Copy your text before you leave this page."
        }
    }
}

extension CapabilityForm {
    /// Whether this Mac has another one than the one this text was written on.
    /// The version alone does not say it: one that was removed and added again
    /// can have the same.
    func isOutdated(by installed: [PluginPackage]) -> Bool {
        guard let editing, let now = installed.first(where: { $0.id == editing.id }) else { return false }
        return now != editing
    }
}
