import Foundation
import Security

/// A disk image a browser downloaded marks every file in it as quarantined,
/// and a copy made by code keeps that mark. macOS then runs the installed copy
/// from a randomized read-only folder (App Translocation), where ASTRA is not
/// in Applications and offers to install itself again, with no way out.
/// Finder clears the mark when a person drags an app into place; the guided
/// installer does the same, but only for a copy that is the running app's own
/// code (same code directory hash), which macOS already let this process run.
/// Any other copy keeps its mark, and Gatekeeper judges it.
enum ApplicationQuarantine {
    enum Outcome: Equatable, Sendable {
        case notQuarantined
        case released(itemCount: Int)
        case keptUnverifiedCode
        /// Some marks stayed: the copy would still open as the installer.
        case incomplete(releasedCount: Int, failedCount: Int, firstFailure: String)
    }

    static let attributeName = "com.apple.quarantine"

    static func releaseIfCodeMatchesRunningApp(_ bundle: URL) -> Outcome {
        release(in: bundle, matchesRunningCode: copyMatchesRunningCode)
    }

    static func release(
        in bundle: URL,
        matchesRunningCode: (URL) -> Bool,
        removeMark: (String) -> Int32? = removeMark(at:)
    ) -> Outcome {
        let quarantined = quarantinedItems(in: bundle)
        guard !quarantined.isEmpty else { return .notQuarantined }
        guard matchesRunningCode(bundle) else { return .keptUnverifiedCode }
        var failures: [String] = []
        for path in quarantined {
            guard let failure = removeMark(path) else { continue }
            let relative = path.hasPrefix(bundle.path) ? String(path.dropFirst(bundle.path.count)) : path
            failures.append("\(relative.isEmpty ? "/" : relative) errno=\(failure)")
        }
        guard let first = failures.first else { return .released(itemCount: quarantined.count) }
        return .incomplete(releasedCount: quarantined.count - failures.count, failedCount: failures.count, firstFailure: first)
    }

    /// Removes the mark from one item: nil when it's gone, else the error. An
    /// item the person owns but can't write, which a build can leave, gets
    /// owner write access only long enough to drop it; permissions aren't
    /// part of the code signature.
    static func removeMark(at path: String) -> Int32? {
        if removexattr(path, attributeName, XATTR_NOFOLLOW) == 0 || errno == ENOATTR { return nil }
        let failure = errno
        var info = stat()
        guard failure == EACCES || failure == EPERM,
              lstat(path, &info) == 0,
              info.st_uid == getuid(),
              info.st_mode & S_IFMT != S_IFLNK,
              info.st_mode & S_IWUSR == 0,
              chmod(path, (info.st_mode & 0o7777) | S_IWUSR) == 0 else { return failure }
        let removed = removexattr(path, attributeName, XATTR_NOFOLLOW) == 0 || errno == ENOATTR
        let retryFailure = errno
        _ = chmod(path, info.st_mode & 0o7777)
        return removed ? nil : retryFailure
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

    /// Why a copy doesn't count as the running app's code.
    enum MatchFailure: Error, Equatable {
        case runningCodeUnavailable(OSStatus)
        case runningCodeUnsigned
        case copyUnreadable(OSStatus)
        case copyInvalid(OSStatus)
        case copyUnsigned
        case differentCode
    }

    static func copyMatchesRunningCode(_ bundle: URL) -> Bool {
        (try? verifyCopyMatchesRunningCode(bundle)) != nil
    }

    /// The same code, not merely the same signer: a designated requirement
    /// names the signer and bundle identifier, which another build by the same
    /// signer also satisfies. So the copy must be validly signed (every
    /// architecture, nested code, strictly) and its code directory hash must
    /// equal the running app's.
    static func verifyCopyMatchesRunningCode(_ bundle: URL) throws {
        try verify(bundle, matchesCodeHash: runningCodeHash())
    }

    static func runningCodeHash() throws -> Data {
        var running: SecCode?
        let copied = SecCodeCopySelf([], &running)
        guard copied == errSecSuccess, let running else { throw MatchFailure.runningCodeUnavailable(copied) }
        var runningStatic: SecStaticCode?
        let resolved = SecCodeCopyStaticCode(running, [], &runningStatic)
        guard resolved == errSecSuccess, let runningStatic else { throw MatchFailure.runningCodeUnavailable(resolved) }
        guard let hash = codeHash(of: runningStatic) else { throw MatchFailure.runningCodeUnsigned }
        return hash
    }

    static func verify(_ bundle: URL, matchesCodeHash expected: Data) throws {
        var copy: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(bundle as CFURL, [], &copy)
        guard created == errSecSuccess, let copy else { throw MatchFailure.copyUnreadable(created) }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures) | UInt32(kSecCSStrictValidate) | UInt32(kSecCSCheckNestedCode))
        let validity = SecStaticCodeCheckValidity(copy, flags, nil)
        guard validity == errSecSuccess else { throw MatchFailure.copyInvalid(validity) }
        guard let hash = codeHash(of: copy) else { throw MatchFailure.copyUnsigned }
        guard hash == expected else { throw MatchFailure.differentCode }
    }

    /// The code directory hash of the slice this Mac runs.
    static func codeHash(of code: SecStaticCode) -> Data? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              let information = information as? [String: Any] else { return nil }
        return information[kSecCodeInfoUnique as String] as? Data
    }
}
