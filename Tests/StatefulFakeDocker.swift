import Foundation
import ASTRACore
@testable import ASTRA

/// A Docker that remembers. It keeps images, containers and volumes the way
/// the real one does, for as much of its command line as ASTRA uses.
final class StatefulFakeDocker: BinaryRunner, @unchecked Sendable {
    struct Image { var id: String; var labels: [String: String] = [:]; var user = ""; var environment = ["PATH=/usr/bin:/bin"] }
    struct Container { var labels: [String: String]; var image: String; var isRunning = false; var volumes: [String] = [] }

    private let lock = NSLock()
    private var _calls: [[String]] = []
    private var _images: [String: Image] = [:]
    private var _containers: [String: Container] = [:]
    private var _volumes: [String: [String: String]] = [:]
    private var _environments: [[String: String]] = []
    private var made = 0

    /// What a command inside a container, or a shell check, gives back.
    var onExec: @Sendable ([String]) -> RunResult = { _ in StatefulFakeDocker.ok() }
    var onProbe: @Sendable ([String]) -> RunResult = { _ in StatefulFakeDocker.ok() }
    var onStart: @Sendable (String) -> RunResult = { _ in StatefulFakeDocker.ok() }
    /// Time a build or a setup command takes, so that two can overlap.
    var workTime: Duration = .zero
    var isDown = false
    var refusesRemoval = false

    static func ok(_ text: String = "") -> RunResult { RunResult(outcome: .exited(code: 0), stdout: text, stderr: "") }
    static func failed(_ text: String, code: Int32 = 1) -> RunResult { RunResult(outcome: .exited(code: code), stdout: "", stderr: text) }

    var calls: [[String]] { lock.withLock { _calls } }
    var images: [String: Image] { get { lock.withLock { _images } } set { lock.withLock { _images = newValue } } }
    var containers: [String: Container] { get { lock.withLock { _containers } } set { lock.withLock { _containers = newValue } } }
    var volumes: [String: [String: String]] { get { lock.withLock { _volumes } } set { lock.withLock { _volumes = newValue } } }
    var environments: [[String: String]] { lock.withLock { _environments } }
    func forgetCalls() { lock.withLock { _calls = [] } }

    /// The commands people wrote, as run in a container by the setup.
    func commands() -> [String] {
        calls.filter { $0.first == "exec" && !$0.contains("--user") }.map { $0.last ?? "" }
    }
    func count(_ prefix: String...) -> Int { calls.filter { $0.starts(with: prefix) }.count }

    var runtime: DockerRuntimeResolution {
        DockerRuntimeResolver.resolution(executablePath: "/fake/docker", environment: ["PATH": "/usr/bin:/bin"])
    }

    func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?, stdin: Data?) async -> RunResult {
        await run(path: path, args: args, timeout: timeout, environment: environment)
    }

    func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?) async -> RunResult {
        lock.withLock { _calls.append(args); _environments.append(environment ?? [:]) }
        if Task.isCancelled { return RunResult(outcome: .cancelled, stdout: "", stderr: "") }
        if isDown { return Self.failed("Cannot connect to the Docker daemon at unix:///fake.sock. Is the docker daemon running?") }
        if ["build", "pull"].contains(args[0]) || (args[0] == "exec" && !args.contains("--user")) {
            try? await Task.sleep(for: workTime)
            if Task.isCancelled { return RunResult(outcome: .cancelled, stdout: "", stderr: "") }
        }
        return lock.withLock { answer(args) }
    }

    private func image(_ name: String) -> (tag: String, image: Image)? {
        if let found = _images[name] { return (name, found) }
        return _images.first { $0.value.id == name }.map { ($0.key, $0.value) }
    }

    private func answer(_ args: [String]) -> RunResult {
        let last = args.last ?? ""
        switch (args[0], args.count > 1 ? args[1] : "") {
        case ("context", _): return Self.ok("default\tunix:///fake.sock\n")
        case ("image", "inspect"):
            guard let (tag, image) = image(last) else { return Self.failed("Error: No such image: \(last)") }
            if args[3] == "{{.Id}}" { return Self.ok(image.id + "\n") }
            // As Docker 29 does, what the image does not set is left out, and
            // asking for one such field is an error.
            guard args[3] == "{{json .}}" else { return Self.failed("template parsing error: map has no entry for key") }
            var config: [String: Any] = [:]
            if !image.user.isEmpty { config["User"] = image.user }
            if !image.environment.isEmpty { config["Env"] = image.environment }
            if !image.labels.isEmpty { config["Labels"] = image.labels }
            let answer: [String: Any] = ["Id": image.id, "RepoTags": tag.hasPrefix("<none>") ? [] : [tag], "Config": config]
            return Self.ok(String(decoding: (try? JSONSerialization.data(withJSONObject: answer)) ?? Data(), as: UTF8.self))
        case ("image", "ls"):
            let wanted = labels(args)
            let found = _images.filter { image in wanted.allSatisfy { $0.value == nil ? image.value.labels[$0.key] != nil : image.value.labels[$0.key] == $0.value } }
            return Self.ok(found.map { args.contains("-q") ? $0.value.id : $0.key }.joined(separator: "\n"))
        case ("image", "rm"):
            guard let (tag, image) = image(last) else { return Self.failed("Error: No such image: \(last)") }
            if !args.contains("-f"), _containers.values.contains(where: { $0.image == image.id }) {
                return Self.failed("conflict: unable to remove repository reference (must force)")
            }
            _images[tag] = nil
            return Self.ok()
        case ("build", _), ("pull", _):
            made += 1
            _images[args[0] == "pull" ? last : args[2]] = Image(id: "sha256:made\(made)")
            return Self.ok()
        case ("run", _): return onProbe(args)
        case ("container", "inspect"):
            guard let found = _containers[last] else { return Self.failed("Error: No such container: \(last)") }
            return Self.ok("\(found.isRunning)\t\(found.labels["com.coral.astra.plan"] ?? "")\n")
        case ("create", _):
            let name = args[(args.firstIndex(of: "--name") ?? 0) + 1]
            guard _containers[name] == nil else { return Self.failed("Conflict. The container name is already in use") }
            let entry = args.firstIndex(of: "--entrypoint") ?? 0
            let base = args[entry + 2]
            guard let image = image(base) else { return Self.failed("Error: No such image: \(base)") }
            let own = pairs(args, "--label")
            let mounts = args.indices.filter { args[$0] == "--volume" }.map { args[$0 + 1] }.filter { !$0.hasPrefix("/") }
            _containers[name] = Container(
                labels: image.image.labels.merging(own) { $1 }, image: image.image.id,
                volumes: mounts.map { String($0.split(separator: ":")[0]) }
            )
            for volume in _containers[name]!.volumes where _volumes[volume] == nil { _volumes[volume] = [:] }
            return Self.ok()
        case ("start", _), ("restart", _):
            guard _containers[last] != nil else { return Self.failed("Error: No such container: \(last)") }
            let result = onStart(last)
            if result.isSuccess { _containers[last]?.isRunning = true }
            return result
        case ("stop", _):
            guard _containers[last] != nil else { return Self.failed("Error: No such container: \(last)") }
            _containers[last]?.isRunning = false
            return Self.ok()
        case ("rm", _):
            guard let found = _containers[last] else { return Self.failed("Error: No such container: \(last)") }
            guard !refusesRemoval else { return Self.failed("removal of container \(last) is already in progress") }
            guard args.contains("-f") || !found.isRunning else { return Self.failed("cannot remove container: container is running") }
            _containers[last] = nil
            return Self.ok()
        case ("commit", _):
            guard let found = _containers[args[1]] else { return Self.failed("Error: No such container") }
            made += 1
            let id = "sha256:made\(made)"
            let tag = args.count > 2 ? last : "<none>\(made)"
            if let old = _images[tag] { _images["<none>old\(made)"] = old }
            _images[tag] = Image(id: id, labels: found.labels)
            return Self.ok(id + "\n")
        case ("tag", _):
            guard let (_, image) = image(args[1]) else { return Self.failed("Error: No such image: \(args[1])") }
            made += 1
            if let old = _images[last] { _images["<none>old\(made)"] = old }
            // A named image is no longer listed without a name.
            _images = _images.filter { !$0.key.hasPrefix("<none>") || $0.value.id != image.id }
            _images[last] = image
            return Self.ok()
        case ("volume", "inspect"):
            return _volumes[last] == nil ? Self.failed("Error: No such volume: \(last)") : Self.ok(last)
        case ("volume", "create"):
            _volumes[last] = pairs(args, "--label")
            return Self.ok(last)
        case ("volume", "ls"):
            let wanted = labels(args)
            let found = _volumes.filter { volume in wanted.allSatisfy { volume.value[$0.key] == $0.value } }
            return Self.ok(found.map { "\($0.key)\t\($0.value["com.coral.astra.checkout"] ?? "")" }.joined(separator: "\n"))
        case ("volume", "rm"):
            guard !_containers.values.contains(where: { $0.volumes.contains(last) }) else { return Self.failed("volume is in use") }
            _volumes[last] = nil
            return Self.ok()
        case ("ps", _):
            let wanted = labels(args)
            let found = _containers.filter { container in wanted.allSatisfy { container.value.labels[$0.key] == $0.value } }
            return Self.ok(found.map {
                [$0.key, $0.value.isRunning ? "running" : "exited", $0.value.labels["com.coral.astra.task"] ?? "",
                 $0.value.labels["com.coral.astra.setup"] ?? ""].joined(separator: "\t")
            }.joined(separator: "\n"))
        case ("exec", _):
            let name = args[(args.firstIndex { _containers[$0] != nil }) ?? 0]
            guard _containers[name]?.isRunning == true else { return Self.failed("Error: container is not running") }
            return onExec(args)
        default: return Self.failed("unknown command: \(args.joined(separator: " "))", code: 125)
        }
    }

    private func pairs(_ args: [String], _ flag: String) -> [String: String] {
        Dictionary(args.indices.filter { args[$0] == flag }.map { index in
            let parts = args[index + 1].split(separator: "=", maxSplits: 1).map(String.init)
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }) { $1 }
    }

    private func labels(_ args: [String]) -> [String: String?] {
        Dictionary(args.indices.filter { args[$0] == "--filter" }.map { index in
            let parts = args[index + 1].dropFirst("label=".count).split(separator: "=", maxSplits: 1).map(String.init)
            return (parts[0], parts.count > 1 ? parts[1] : nil)
        }) { $1 }
    }
}
