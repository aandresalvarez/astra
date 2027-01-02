import AppKit
import Darwin
import Foundation
import os
import ASTRACore

/// One MCP server that is started for a check, and asked over its input and
/// output, one message per line. It runs in a process group and in an empty
/// folder of its own, and both are gone when `stop` returns.
///
/// Everything but the waiting happens on `queue`. The pipes are read one piece
/// at a time and only as long as an answer can come: a server can write without
/// end, and a program that it left behind can keep them open for ever.
final class MCPServerProcess: MCPServerLink, @unchecked Sendable {
    struct Launch: Sendable {
        let path: String
        let arguments: [String]
        let environment: [String: String]
    }

    /// How long a server may take to go, first by itself and then after SIGTERM.
    struct Goodbye: Sendable {
        var byItself: TimeInterval = 1
        var afterTerm: TimeInterval = 2
    }

    private static let byteLimit = 4_000_000
    /// Of what it writes to its errors, only the end is kept.
    private static let errorLimit = 16_000
    private static let pieceSize = 65_536

    private let queue = DispatchQueue(label: "astra.mcp-server-check", qos: .userInitiated)
    private let goodbye: Goodbye
    private let folder: URL
    /// Left when the server itself is gone, before it is reaped: until then
    /// nobody else can get its number, and so the group is surely its own.
    private let running = DispatchGroup()

    private var pid: pid_t = 0
    private var input: Int32 = -1
    private var output: DispatchSourceRead?
    private var errors: DispatchSourceRead?
    private var lines = Data()
    private var received = 0
    private var receivedErrors = 0
    private var errorText = Data()
    private var waiting: (id: Int, answer: CheckedContinuation<Data, Error>)?
    /// Why no further answer can come.
    private var over: Error?

    private init(goodbye: Goodbye) {
        self.goodbye = goodbye
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-mcp-check-\(UUID().uuidString)", isDirectory: true)
    }

    static func start(_ launch: Launch, goodbye: Goodbye = Goodbye()) async throws -> MCPServerProcess {
        try Task.checkCancellation()
        let server = MCPServerProcess(goodbye: goodbye)
        try await withCheckedThrowingContinuation { (started: CheckedContinuation<Void, Error>) in
            server.queue.async { started.resume(with: Result { try server.launch(launch) }) }
        }
        return server
    }

    // MARK: - Talking

    func ask(_ request: Data, id: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer in
                queue.async {
                    if let over = self.over { return answer.resume(throwing: over) }
                    self.waiting = (id, answer)
                    self.send(request)
                }
            }
        } onCancel: {
            queue.async { self.finish(CancellationError()) }
        }
    }

    func tell(_ notification: Data) async throws {
        queue.async { if self.over == nil { self.send(notification) } }
    }

    func agree(on version: String) async {}

    /// Why it did not answer in time: with what it wrote meanwhile, or because
    /// the program that starts it was not done yet.
    func silence() async -> MCPServerProblem {
        await withCheckedContinuation { answer in
            queue.async {
                let line = MCPServerText.starterLine(self.errorOutput)
                answer.resume(returning: line.map(MCPServerProblem.starterFailed) ?? .noAnswer(self.lastWords))
            }
        }
    }

    // MARK: - Leaving

    /// Closes its input, which tells a server to go; then SIGTERM, then SIGKILL
    /// for the whole group. It ends also when the task that waits is cancelled.
    func stop() async {
        await withCheckedContinuation { stopped in
            ProcessWaitExecutor.submit {
                self.stopAndWait()
                stopped.resume()
            }
        }
    }

    private func stopAndWait() {
        // Not waited for: what ends the server may not depend on what it sends.
        queue.async {
            self.finish(CancellationError())
            self.closeInput()
        }
        let group = pid
        let hasLeft = running.wait(timeout: .now() + goodbye.byItself) == .success
        if !hasLeft || Self.hasOthers(in: group) {
            ProcessGroupSpawn.signalProcessGroup(group, signal: SIGTERM)
            let deadline = Date(timeIntervalSinceNow: goodbye.afterTerm)
            _ = running.wait(timeout: .now() + goodbye.afterTerm)
            while Self.hasOthers(in: group), Date() < deadline { usleep(20_000) }
        }
        ProcessGroupSpawn.signalProcessGroup(group, signal: SIGKILL)
        // Once it is reaped, another process may get its number.
        MCPServerProcesses.forget(group)
        if running.wait(timeout: .now() + 2) == .success {
            Self.reap(group)
        } else {
            // Not even SIGKILL ends a wait inside the system. It goes later.
            ProcessWaitExecutor.submit { Self.reap(group) }
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private static func reap(_ pid: pid_t) {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
    }

    /// Whether the group has a process besides its first one.
    static func hasOthers(in group: pid_t) -> Bool {
        guard group > 0 else { return false }
        var members = [pid_t](repeating: 0, count: 128)
        let count = proc_listpgrppids(group, &members, Int32(members.count * MemoryLayout<pid_t>.stride))
        return members.prefix(max(0, Int(count))).contains { $0 > 0 && $0 != group }
    }

    // MARK: - On the queue

    private func launch(_ launch: Launch) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        do {
            try spawn(launch)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func spawn(_ launch: Launch) throws {
        let failure = MCPServerProblem.notStarted((launch.path as NSString).lastPathComponent)
        var pipes: [MCPServerPipe] = []
        defer { pipes.forEach { $0.closeAll() } }
        for _ in 0..<3 {
            guard let pipe = MCPServerPipe() else { throw failure }
            pipes.append(pipe)
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_adddup2(&actions, pipes[0].read, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[1].write, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[2].write, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, folder.path) == 0,
              ProcessGroupSpawn.configureNewProcessGroup(&attributes) else { throw failure }

        var arguments: [UnsafeMutablePointer<CChar>?] = ([launch.path] + launch.arguments).map { strdup($0) } + [nil]
        var environment: [UnsafeMutablePointer<CChar>?] = launch.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            arguments.forEach { free($0) }
            environment.forEach { free($0) }
        }
        var child: pid_t = 0
        guard posix_spawn(&child, launch.path, &actions, &attributes, &arguments, &environment) == 0 else { throw failure }

        pid = child
        MCPServerProcesses.remember(child, folder: folder)
        input = pipes[0].takeWrite()
        output = read(pipes[1].takeRead()) { [unowned self] in take(output: $0) }
        errors = read(pipes[2].takeRead()) { [unowned self] in take(errors: $0) }
        running.enter()
        ProcessWaitExecutor.submit { [child] in
            var information = siginfo_t()
            while waitid(P_PID, id_t(child), &information, WEXITED | WNOWAIT) == -1, errno == EINTR {}
            self.queue.async { self.hasEnded() }
            self.running.leave()
        }
    }

    private func read(_ descriptor: Int32, _ take: @escaping (Data) -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self, weak source] in
            // One piece, and then whatever else waits on the queue.
            if !Self.readPiece(descriptor, take) {
                source?.cancel()
                // Without its output it can answer nothing. Why it stopped is
                // known a moment later, when the process is gone.
                self?.outputClosed(descriptor)
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.activate()
        return source
    }

    /// Reads at most one piece of what is there. False when the other side is
    /// closed.
    private static func readPiece(_ descriptor: Int32, _ take: (Data) -> Void) -> Bool {
        var bytes = [UInt8](repeating: 0, count: pieceSize)
        var count = Darwin.read(descriptor, &bytes, bytes.count)
        while count == -1, errno == EINTR { count = Darwin.read(descriptor, &bytes, bytes.count) }
        guard count > 0 else { return count == -1 && errno == EAGAIN }
        take(Data(bytes[0..<count]))
        return true
    }

    private func outputClosed(_ descriptor: Int32) {
        guard output?.isCancelled == true, over == nil else { return }
        queue.asyncAfter(deadline: .now() + 0.5) { self.finish(self.end) }
    }

    private func take(output data: Data) {
        guard over == nil else { return }
        received += data.count
        guard received <= Self.byteLimit else { return finish(MCPServerProblem.tooMuch) }
        var rest = data[...]
        while let end = rest.firstIndex(of: 0x0A) {
            take(line: lines + rest[..<end])
            lines = Data()
            rest = rest[rest.index(after: end)...]
        }
        lines.append(rest)
    }

    /// A server that also writes its log here is still a server. A message is an
    /// object, and only what looks like one is worth reading as JSON.
    private func take(line: Data) {
        guard let waiting, line.first(where: { $0 != 0x20 && $0 != 0x09 }) == UInt8(ascii: "{"),
              MCPServerMessage.isAnswer(line, to: waiting.id) else { return }
        self.waiting = nil
        waiting.answer.resume(returning: line)
    }

    private func take(errors data: Data) {
        guard over == nil else { return }
        receivedErrors += data.count
        guard receivedErrors <= Self.byteLimit else { return finish(MCPServerProblem.tooMuch) }
        errorText.append(data)
        if errorText.count > Self.errorLimit { errorText = Data(errorText.suffix(Self.errorLimit)) }
    }

    /// What it wrote before it ended is still in the pipes. They hold no more
    /// than a piece or two; what comes after that is from somebody else.
    private func hasEnded() {
        for (source, take) in [(output, take(output:)), (errors, take(errors:))] {
            for _ in 0..<2 {
                guard let source, !source.isCancelled else { break }
                guard Self.readPiece(Int32(source.handle), take) else { break }
            }
        }
        finish(end)
    }

    private var errorOutput: String { String(decoding: errorText, as: UTF8.self) }
    private var lastWords: String? { MCPServerText.tellingLine(errorOutput) }

    /// Why it stopped, and who said so.
    private var end: MCPServerProblem {
        MCPServerText.starterLine(errorOutput).map(MCPServerProblem.starterFailed) ?? .ended(lastWords)
    }

    /// The first reason counts. Nothing is read after it.
    private func finish(_ reason: Error) {
        guard over == nil else { return }
        over = reason
        output?.cancel()
        errors?.cancel()
        waiting?.answer.resume(throwing: reason)
        waiting = nil
    }

    /// A message is far smaller than what a pipe holds, so it goes out at once.
    /// When the server is gone, its end tells why.
    private func send(_ message: Data) {
        guard input >= 0 else { return }
        let line = message + [0x0A]
        line.withUnsafeBytes { bytes in
            while write(input, bytes.baseAddress, bytes.count) == -1, errno == EINTR {}
        }
    }

    private func closeInput() {
        guard input >= 0 else { return }
        close(input)
        input = -1
    }
}

/// The two ends of a pipe that only the child of this launch inherits.
private final class MCPServerPipe {
    private(set) var read: Int32
    private(set) var write: Int32

    init?() {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return nil }
        (read, write) = (ends[0], ends[1])
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    }

    func takeRead() -> Int32 {
        defer { read = -1 }
        _ = fcntl(read, F_SETFL, O_NONBLOCK)
        return read
    }

    /// Writing to a server that is gone is an error here, and no signal that
    /// ends the app.
    func takeWrite() -> Int32 {
        defer { write = -1 }
        _ = fcntl(write, F_SETNOSIGPIPE, 1)
        _ = fcntl(write, F_SETFL, O_NONBLOCK)
        return write
    }

    func closeAll() {
        if read >= 0 { close(read) }
        if write >= 0 { close(write) }
        (read, write) = (-1, -1)
    }
}

/// The servers that run for a check right now. When the app quits, nobody waits
/// for `stop`, so they are ended here.
enum MCPServerProcesses {
    private static let live = OSAllocatedUnfairLock(initialState: [pid_t: URL]())
    private static let quitObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification, object: nil, queue: nil
    ) { _ in stopAll() }

    static func remember(_ group: pid_t, folder: URL) {
        _ = quitObserver
        live.withLock { $0[group] = folder }
    }

    static func forget(_ group: pid_t) {
        live.withLock { $0[group] = nil }
    }

    static var groups: [pid_t] { live.withLock { Array($0.keys) } }

    /// A moment to go by themselves, and then the end. Only for those that are
    /// still here: `stop` forgets a server before it gives its number back, so
    /// under the lock the number cannot be somebody else's.
    static func stopAll() {
        let folders = signalAll(SIGTERM)
        guard !folders.isEmpty else { return }
        usleep(300_000)
        signalAll(SIGKILL)
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
    }

    @discardableResult
    private static func signalAll(_ signal: Int32) -> [URL] {
        live.withLock { servers in
            for group in servers.keys { ProcessGroupSpawn.signalProcessGroup(group, signal: signal) }
            return Array(servers.values)
        }
    }
}
