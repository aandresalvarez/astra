import Darwin
import Foundation
import SwiftData
import ASTRAModels

/// A protected pointer to the journal, never a second termination receipt.
/// The stable per-key kernel lock covers every read and replacement here.
struct RuntimeProviderOwnershipReference: Codable, Equatable, Sendable {
    let journalRoot: String
    let taskID: UUID
    let ownerID: UUID
    var taskOwnerID: StoredModelID? = nil

    /// The journal's own record for this pointer. Reading it never changes the journal.
    func journalRecord() throws -> RuntimeExecutionOwnerRecord { try record() }

    private func record() throws -> RuntimeExecutionOwnerRecord {
        var info = stat()
        guard journalRoot.hasPrefix("/"), lstat(journalRoot, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw RuntimeExecutionOwnerStore.Failure.unreadable
        }
        let store = RuntimeExecutionOwnerStore(root: URL(fileURLWithPath: journalRoot))
        let record: RuntimeExecutionOwnerRecord
        let records = try store.records().filter { $0.taskID == taskID }
        let matches: [RuntimeExecutionOwnerRecord]
        if let taskOwnerID {
            // Follow this row's journal across generations, including a
            // legacy file kept in place for an already-launched SSH helper.
            matches = records.filter { $0.taskOwnerID == taskOwnerID }
        } else {
            matches = records.filter { $0.ownerID == ownerID || $0.legacyReferenceOwnerID == ownerID }
        }
        guard matches.count == 1, let match = matches.first else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
        record = match
        return record
    }

    static func handoff(in directory: ProviderSharedStateDirectory, name: String, key: AgentRuntimeSharedStateKey, to next: Self?,
                        verifyLease: () throws -> Void, prepare: () throws -> Void) throws {
        try verifyLease()
        if let previous = try read(in: directory, name: name) {
            let record = try previous.record()
            // Admission of a successor under the same task journal has already
            // verified the previous generation. Only that admitted owner may
            // replace its own pointer while the new journal is unreleased.
            let sameJournalOwner = next?.journalRoot == previous.journalRoot
                && next?.taskID == previous.taskID && next?.taskOwnerID == record.taskOwnerID
                && next?.ownerID == record.ownerID

            guard sameJournalOwner || record.resourcesReleased == true
                    || record.providerSharedStateReleased == true || record.canRecoverPreparation else {
                throw RuntimeProviderResourceRegistry.Block(key: key, record: record, journalRoot: previous.journalRoot)
            }
        }
        try prepare()
        if let next {
            let record = try next.record()
            guard record.ownerID == next.ownerID, record.providerSharedStateKey == key.rawValue,
                  record.cancellationRequested != true else { throw RuntimeExecutionOwnerStore.Failure.busy }
        }
        try verifyLease()
        if let next {
            try save(next, in: directory, name: name)
        } else if unlinkat(directory.descriptor, name, 0) != 0 && errno != ENOENT {
            throw RuntimeExecutionOwnerStore.Failure.writeFailed
        }
    }

    /// Read another key's pointer without migrating it. Its journal remains
    /// the only release authority, including across stores and app restarts.
    static func assertCompatible(in directory: ProviderSharedStateDirectory, name: String, key: AgentRuntimeSharedStateKey,
                                 next: Self?, reading: Bool = false, exactKey: Bool = false) throws {
        guard let previous = try read(in: directory, name: name) else { return }
        let record = try previous.record()
        let sameOwner = next?.journalRoot == previous.journalRoot && next?.taskID == previous.taskID
            && next?.taskOwnerID == record.taskOwnerID && next?.ownerID == record.ownerID
        guard !sameOwner, record.resourcesReleased != true, record.providerSharedStateReleased != true,
              !record.canRecoverPreparation else { return }
        // An exact pointer to the same owner must be accounted for by the current
        // writer or by a proven writer in that owner's history.
        let requireExactWriter = exactKey && previous.ownerID == record.ownerID
        let missingClaims = record.resourceClaims == nil && (exactKey || record.runtime == key.runtimeName)
        let store = reading ? RuntimeExecutionOwnerStore(root: URL(fileURLWithPath: previous.journalRoot)) : nil
        if missingClaims || RuntimeProviderResourceRegistry.conflicts(key, record: record,
            checkingHistoryIn: store, requireExactWriter: requireExactWriter) {
            throw RuntimeProviderResourceRegistry.Block(key: key, record: record, journalRoot: previous.journalRoot, missingClaims: missingClaims)
        }
    }

    private static func read(in directory: ProviderSharedStateDirectory, name: String) throws -> Self? {
        try contents(in: directory, name: name)?.reference
    }

    /// The validated pointer with its exact bytes and inode times, for a review
    /// that must prove the pointer did not change before retiring it.
    static func contents(in directory: ProviderSharedStateDirectory, name: String) throws -> (reference: Self, bytes: Data, info: stat)? {
        let fd = openat(directory.descriptor, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw RuntimeExecutionOwnerStore.Failure.unreadable
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0, info.st_size < 4096 else {
            throw RuntimeExecutionOwnerStore.Failure.unreadable
        }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        guard Darwin.read(fd, &bytes, bytes.count) == bytes.count else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
        do { return (try JSONDecoder().decode(Self.self, from: Data(bytes)), Data(bytes), info) }
        catch { throw RuntimeExecutionOwnerStore.Failure.unreadable }
    }

    private static func save(_ reference: Self, in directory: ProviderSharedStateDirectory, name: String) throws {
        let data = try JSONEncoder().encode(reference)
        let temporary = UUID().uuidString + ".tmp"
        let fd = openat(directory.descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw RuntimeExecutionOwnerStore.Failure.writeFailed }
        defer { close(fd); unlinkat(directory.descriptor, temporary, 0) }
        let count = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == data.count, fsync(fd) == 0, renameat(directory.descriptor, temporary, directory.descriptor, name) == 0 else {
            throw RuntimeExecutionOwnerStore.Failure.writeFailed
        }
        guard fsync(directory.descriptor) == 0 else { throw RuntimeExecutionOwnerStore.Failure.writeFailed }
    }
}
