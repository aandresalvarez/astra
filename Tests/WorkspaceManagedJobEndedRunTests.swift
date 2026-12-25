import Foundation
import Testing
@testable import WorkspaceToolSupport

/// A job lives in its run's container, and its record stays in the task
/// folder, where a later run of the task can ask about it.
@Suite("A workspace job whose run ended")
struct WorkspaceManagedJobEndedRunTests {
    private func manager(root: URL, container: String, endpoint: String? = "unix:///tmp/first.sock") -> DockerWorkspaceJobManager {
        let configuration = WorkspaceToolConfiguration(
            dockerExecutable: root.appendingPathComponent("docker").path,
            image: "test:1", containerName: container, workdir: "/workspace", network: "bridge",
            taskID: "task-1", runID: "run-1",
            mounts: [WorkspaceDockerMount(hostPath: root.path, containerPath: "/workspace", access: "rw", role: "workspace")],
            jobRootHostPath: root.appendingPathComponent("jobs").path, jobRootContainerPath: "/workspace/jobs",
            dockerClientConfigPath: root.appendingPathComponent("docker-client").path,
            dockerHost: endpoint
        )
        return DockerWorkspaceJobManager(configuration: configuration, executor: DockerWorkspaceCommandExecutor(configuration: configuration))
    }

    /// The task folder with a `docker` that answers `inspect` of the first
    /// run's container with the given shell command once `later` is called,
    /// and as a container that runs until then.
    private func fixture(inspect: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-ended-job-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        case "$*" in
          "inspect "*astra-first) if [ -e "$(dirname "$0")/later" ]; then \(inspect); else echo true 2026-12-20T10:00:00Z; fi ;;
          inspect*) echo true 2026-12-20T12:00:00Z ;;
          *) exit 0 ;;
        esac
        """
        let docker = root.appendingPathComponent("docker")
        try script.write(to: docker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker.path)
        return root
    }

    private func later(_ root: URL) throws { try Data().write(to: root.appendingPathComponent("later")) }

    @Test("Reads as not finished once Docker says its container is gone, and as running until then", arguments: [
        ("echo 'Error: No such object' >&2; exit 1", true),
        ("echo false 2026-12-20T10:00:00Z", true),
        ("echo true 2026-12-20T10:00:00Z", false),
        ("echo 'Cannot connect to the Docker daemon' >&2; exit 1", false)
    ])
    func jobOfAnEarlierRun(inspect: String, ended: Bool) throws {
        let root = try fixture(inspect: inspect)
        defer { try? FileManager.default.removeItem(at: root) }
        let job = manager(root: root, container: "astra-first")
            .start(command: "dbt build", timeoutSeconds: nil, label: nil, progressProbe: nil)
        #expect(job.status == .running && job.containerName == "astra-first")
        try later(root)

        let later = manager(root: root, container: "astra-second").wait(jobID: job.jobID, timeoutSeconds: 1)

        #expect(later.status == (ended ? .failed : .running))
        #expect((later.message == DockerWorkspaceJobManager.endedWithRunMessage) == ended)
    }

    @Test("A job does not start when Docker does not say when its container was started")
    func noStartTime() throws {
        let root = try fixture(inspect: "echo 'Cannot connect to the Docker daemon' >&2; exit 1")
        defer { try? FileManager.default.removeItem(at: root) }
        try later(root)
        let job = manager(root: root, container: "astra-first")
            .start(command: "dbt build", timeoutSeconds: nil, label: nil, progressProbe: nil)
        #expect(job.status == .failed && job.containerStart == nil)
        // No record that a later message would read as a job still running.
        #expect((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("jobs").path))?.isEmpty != false)
    }

    @Test("The task's next run starts the same container again, without the job")
    func containerWasStartedAgain() throws {
        let root = try fixture(inspect: #"echo "true $(cat "$(dirname "$0")/started")""#)
        defer { try? FileManager.default.removeItem(at: root) }
        let started = root.appendingPathComponent("started")
        try "2026-12-20T10:00:00Z".write(to: started, atomically: true, encoding: .utf8)
        try later(root)
        let job = manager(root: root, container: "astra-first")
            .start(command: "dbt build", timeoutSeconds: nil, label: nil, progressProbe: nil)
        #expect(job.containerStart == "2026-12-20T10:00:00Z")
        #expect(manager(root: root, container: "astra-first").status(jobID: job.jobID).status == .running)

        try "2026-12-20T11:00:00Z".write(to: started, atomically: true, encoding: .utf8)
        let later = manager(root: root, container: "astra-first").status(jobID: job.jobID)
        #expect(later.status == .failed && later.message == DockerWorkspaceJobManager.endedWithRunMessage)
    }

    @Test("Another Docker's \"no such object\" says nothing about the job", arguments: ["unix:///tmp/second.sock", nil])
    func anotherDockerDoesNotEndTheJob(endpoint: String?) throws {
        let root = try fixture(inspect: "echo 'Error: No such object' >&2; exit 1")
        defer { try? FileManager.default.removeItem(at: root) }
        let job = manager(root: root, container: "astra-first")
            .start(command: "dbt build", timeoutSeconds: nil, label: nil, progressProbe: nil)
        try later(root)

        #expect(manager(root: root, container: "astra-second", endpoint: endpoint).status(jobID: job.jobID).status == .running)
        #expect(manager(root: root, container: "astra-second").status(jobID: job.jobID).status == .failed)
    }

    @Test("A result written while Docker was answering is kept")
    func resultWrittenDuringTheInspection() throws {
        let result = #"{"status":"succeeded","exitCode":0,"completedAt":"2026-12-20T00:00:00Z"}"#
        let root = try fixture(inspect: """
        for job in "$(dirname "$0")"/jobs/*/; do echo '\(result)' > "$job/result.json"; done
            echo 'Error: No such object' >&2; exit 1
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let job = manager(root: root, container: "astra-first")
            .start(command: "dbt build", timeoutSeconds: nil, label: nil, progressProbe: nil)
        try self.later(root)

        let later = manager(root: root, container: "astra-second").status(jobID: job.jobID)

        #expect(later.status == .succeeded && later.exitCode == 0)
        #expect(later.message != DockerWorkspaceJobManager.endedWithRunMessage)
    }
}
