import Darwin
import Foundation

/// Local cleanup is a fact about this machine, not about what a transcript
/// said: a folder here can only be changed by a process here. Once the
/// provider is reaped and its process group is empty, the kernel's process
/// table says whether anything that launch started is still alive.
///
/// Two public facts tie a process to a launch:
/// - Every launch carries one scope value in its environment. Descendants keep
///   it across `setsid`, `nohup` and reparenting.
/// - The kernel hides the environment of system binaries (`sh`, `perl`,
///   `ssh`). For those, and for anything that cleared its environment: an
///   orphan (its parent is launchd) that started while the provider ran and
///   still has its working directory inside the launch's folder.
///
/// This is an observation, recorded with the proof it informs. Its limits:
/// work handed to another service (launchd, a container runtime, a remote
/// host), and a hidden-environment orphan that left the folder. Remote and
/// container work stay fenced by their own evidence, and the caller does not
/// observe where those are possible.
struct RuntimeLocalSurvivorObservation: Codable, Equatable, Sendable {
    /// What a later observation needs to ask the same question again.
    struct Launch: Codable, Equatable, Sendable {
        let scope: String
        /// Resolved working directory of the provider.
        let root: String
        let provider: RuntimeProcessIdentity
        /// When the provider was first observed gone; closes the start window.
        let ended: Date
    }

    struct Survivor: Codable, Equatable, Sendable {
        let process: RuntimeProcessIdentity
        let name: String
    }

    let launch: Launch
    let observedAt: Date
    /// False when the process table could not be read. Never treated as clean.
    let complete: Bool
    let survivors: [Survivor]

    var clean: Bool { complete && survivors.isEmpty }
}

enum RuntimeExecutionLocalSurvivors {
    /// Avoids KEY/SECRET/TOKEN, which provider shells drop by default.
    static let environmentKey = "ASTRA_EXECUTION_SCOPE"
    static let reportLimit = 8

    static func resolved(_ directory: String) -> String {
        guard let path = realpath(directory, nil) else { return directory }
        defer { free(path) }
        return String(cString: path)
    }

    /// Whether a launch carries what a process-table question needs. One
    /// that does not is answered incomplete without reading the table.
    static func askable(_ launch: RuntimeLocalSurvivorObservation.Launch) -> Bool {
        UUID(uuidString: launch.scope) != nil && launch.root.hasPrefix("/")
    }

    static func incomplete(_ launch: RuntimeLocalSurvivorObservation.Launch, at now: Date = Date()) -> RuntimeLocalSurvivorObservation {
        .init(launch: launch, observedAt: now, complete: false, survivors: [])
    }

    /// One launch, one read of the table. Several launches asked together
    /// share a read through `RuntimeProcessTableReading`.
    static func observe(_ launch: RuntimeLocalSurvivorObservation.Launch, now: Date = Date()) -> RuntimeLocalSurvivorObservation {
        guard askable(launch), let table = RuntimeProcessTable.read(now: now) else { return incomplete(launch, at: now) }
        return table.observe(launch)
    }

    /// A provider's own helpers (MCP servers, a shell winding down) can take a
    /// moment to exit after it does. Counted polls, never a wall-clock budget.
    static func observeSettled(_ launch: RuntimeLocalSurvivorObservation.Launch, polls: Int = 10,
                               pause: useconds_t = 50_000) -> RuntimeLocalSurvivorObservation {
        var observation = observe(launch)
        var remaining = polls
        while remaining > 0, observation.complete, !observation.survivors.isEmpty {
            usleep(pause)
            observation = observe(launch)
            remaining -= 1
        }
        return observation
    }
}

/// One read of this Mac's process table, which any number of launches can
/// then be asked about. The release rule asks about every execution a
/// holder retained, and each question walked the whole table again: a holder
/// with fourteen retained executions cost the waiting loop twenty-eight
/// walks on the main actor per refresh, seconds at a time.
///
/// What a launch is asked does not change: a process carries the launch's
/// scope value, or it is an orphan that started while the provider ran and
/// works inside the launch's folder. The working directory is read only for
/// a process that passes the rest of that test.
final class RuntimeProcessTable {
    struct Entry {
        let identity: RuntimeProcessIdentity
        let parent: pid_t
        let name: String
        /// Every whole `ASTRA_EXECUTION_SCOPE=` entry in its arguments and environment.
        let scopes: Set<String>
    }

    let observedAt: Date
    let entries: [Entry]
    private var directories: [pid_t: String] = [:]
    private let directory: (pid_t) -> String?

    init(observedAt: Date, entries: [Entry], directory: @escaping (pid_t) -> String? = RuntimeProcessTable.workingDirectory) {
        self.observedAt = observedAt
        self.entries = entries
        self.directory = directory
    }

    /// This user's processes other than launchd, or nil when the table cannot be read.
    static func read(now: Date = Date()) -> RuntimeProcessTable? {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 256)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return nil }
        var argumentLimit: Int32 = 0
        var limitSize = MemoryLayout<Int32>.size
        var limitName = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&limitName, 2, &argumentLimit, &limitSize, nil, 0) == 0, argumentLimit > 0 else { return nil }
        let key = Array("\(RuntimeExecutionLocalSurvivors.environmentKey)=".utf8)
        var buffer = [UInt8](repeating: 0, count: Int(argumentLimit))
        let user = getuid()
        var entries: [Entry] = []
        for pid in pids.prefix(Int(count)) where pid > 1 {
            // Another user's process did not inherit from a launch. A zombie
            // has no arguments or directory left, and cannot write.
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize, info.pbi_uid == user else { continue }
            let identity = RuntimeProcessIdentity(pid: pid, startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec)
            var name = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = buffer.count
            let scopes = sysctl(&name, 3, &buffer, &size, nil, 0) == 0 ? Self.scopes(key, in: buffer, count: size) : []
            entries.append(.init(identity: identity, parent: pid_t(info.pbi_ppid), name: processName(info), scopes: scopes))
        }
        return .init(observedAt: now, entries: entries)
    }

    func observe(_ launch: RuntimeLocalSurvivorObservation.Launch) -> RuntimeLocalSurvivorObservation {
        guard RuntimeExecutionLocalSurvivors.askable(launch) else { return RuntimeExecutionLocalSurvivors.incomplete(launch, at: observedAt) }
        var survivors: [RuntimeLocalSurvivorObservation.Survivor] = []
        for entry in entries where entry.identity != launch.provider {
            guard entry.scopes.contains(launch.scope)
                || (entry.parent == 1 && Self.started(entry.identity, during: launch) && isInside(launch.root, entry.identity.pid)) else { continue }
            survivors.append(.init(process: entry.identity, name: entry.name))
        }
        return .init(launch: launch, observedAt: observedAt, complete: true,
                     survivors: Array(survivors.sorted { $0.process.pid < $1.process.pid }.prefix(RuntimeExecutionLocalSurvivors.reportLimit)))
    }

    private func isInside(_ root: String, _ pid: pid_t) -> Bool {
        let found: String
        if let known = directories[pid] { found = known } else {
            guard let read = directory(pid) else { return false }
            directories[pid] = read
            found = read
        }
        return found == root || found.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    static func workingDirectory(_ pid: pid_t) -> String? {
        var paths = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &paths, size) == size else { return nil }
        return withUnsafePointer(to: &paths.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    private static func started(_ process: RuntimeProcessIdentity, during launch: RuntimeLocalSurvivorObservation.Launch) -> Bool {
        let start = (process.startedSeconds, process.startedMicroseconds)
        guard start >= (launch.provider.startedSeconds, launch.provider.startedMicroseconds) else { return false }
        return Double(process.startedSeconds) + Double(process.startedMicroseconds) / 1_000_000 <= launch.ended.timeIntervalSince1970
    }

    /// Environment entries are NUL-terminated strings after the argument
    /// vector. Only a whole entry counts, not a mention inside another, and
    /// its value is everything up to the next NUL.
    static func scopes(_ key: [UInt8], in buffer: [UInt8], count: Int) -> Set<String> {
        guard count > key.count else { return [] }
        return buffer.withUnsafeBytes { bytes -> Set<String> in
            guard let base = bytes.baseAddress else { return [] }
            var found: Set<String> = []
            var offset = 0
            while offset + key.count <= count,
                  let match = memmem(base + offset, count - offset, key, key.count) {
                let start = base.distance(to: UnsafeRawPointer(match))
                offset = start + 1
                guard start > 0, bytes[start - 1] == 0 else { continue }
                var end = start + key.count
                while end < count, bytes[end] != 0 { end += 1 }
                found.insert(String(decoding: bytes[(start + key.count)..<end], as: UTF8.self))
            }
            return found
        }
    }

    /// The executable's short name, for a log line, a receipt and the waiting
    /// message. Identifier characters only: a process can set its own name.
    private static func processName(_ info: proc_bsdinfo) -> String {
        var field = info.pbi_name
        let capacity = MemoryLayout.size(ofValue: field)
        let raw = withUnsafePointer(to: &field) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
        }
        let name = raw.unicodeScalars.filter {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_.-".unicodeScalars.contains($0))
        }
        return name.isEmpty ? "unknown" : String(String.UnicodeScalarView(name.prefix(32)))
    }
}

/// One process-table read shared by every question asked through it, read
/// on the first question that needs it. Pass `observe` where the release
/// rule takes one: a whole lineage, every holder of a banner, and the
/// waiting loop's release pass then cost one walk between them.
final class RuntimeProcessTableReading {
    private let read: () -> RuntimeProcessTable?
    private var table: RuntimeProcessTable??

    init(read: @escaping () -> RuntimeProcessTable? = { RuntimeProcessTable.read() }) {
        self.read = read
    }

    func observe(_ launch: RuntimeLocalSurvivorObservation.Launch) -> RuntimeLocalSurvivorObservation {
        guard RuntimeExecutionLocalSurvivors.askable(launch) else { return RuntimeExecutionLocalSurvivors.incomplete(launch) }
        if table == nil { table = .some(read()) }
        guard let current = table ?? nil else { return RuntimeExecutionLocalSurvivors.incomplete(launch) }
        return current.observe(launch)
    }
}
