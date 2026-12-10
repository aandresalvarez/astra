import Foundation
import Security

/// A disk image a browser downloaded marks every file in it as quarantined,
/// and a copy made by code keeps that mark. macOS then runs the installed copy
/// from a randomized read-only folder (App Translocation), where ASTRA is not
/// in Applications and offers to install itself again, with no way out.
/// Finder clears the mark when a person drags an app into place; the guided
/// installer does the same, but only for a copy whose code satisfies the
/// running app's designated requirement: the code macOS already let this
/// process run. Any other copy keeps its mark, and Gatekeeper judges it.
enum ApplicationQuarantine {
    enum Outcome: Equatable, Sendable {
        case notQuarantined
        case released(itemCount: Int)
        case keptUnverifiedCode
    }

    static let attributeName = "com.apple.quarantine"

    static func releaseIfCodeMatchesRunningApp(_ bundle: URL) -> Outcome {
        release(in: bundle, matchesRunningCode: copyMatchesRunningCode)
    }

    static func release(in bundle: URL, matchesRunningCode: (URL) -> Bool) -> Outcome {
        let quarantined = quarantinedItems(in: bundle)
        guard !quarantined.isEmpty else { return .notQuarantined }
        guard matchesRunningCode(bundle) else { return .keptUnverifiedCode }
        let removed = quarantined.filter { removexattr($0, attributeName, XATTR_NOFOLLOW) == 0 }.count
        return .released(itemCount: removed)
    }

    static func isQuarantined(_ path: String) -> Bool {
        getxattr(path, attributeName, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// The bundle and everything in it that carries the mark, links included
    /// but never followed.
    static func quarantinedItems(in bundle: URL) -> [String] {
        var paths = [bundle.path]
        if let enumerator = FileManager.default.enumerator(atPath: bundle.path) {
            for case let relative as String in enumerator {
                paths.append(bundle.appendingPathComponent(relative).path)
            }
        }
        return paths.filter(isQuarantined)
    }

    static func copyMatchesRunningCode(_ bundle: URL) -> Bool {
        var running: SecCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running else { return false }
        var runningStatic: SecStaticCode?
        guard SecCodeCopyStaticCode(running, [], &runningStatic) == errSecSuccess,
              let runningStatic else { return false }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(runningStatic, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        var copy: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &copy) == errSecSuccess,
              let copy else { return false }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures) | UInt32(kSecCSStrictValidate) | UInt32(kSecCSCheckNestedCode))
        return SecStaticCodeCheckValidity(copy, flags, requirement) == errSecSuccess
    }
}
