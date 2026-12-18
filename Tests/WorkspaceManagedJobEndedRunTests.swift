import Foundation
import Testing
@testable import WorkspaceToolSupport

/// A job lives in its run's container, and its record stays in the task
/// folder, where a later run of the task can ask about it.
@Suite("A workspace job whose run ended")
struct WorkspaceManagedJobEndedRunTests {
    private func manager(root: URL, container: String) -> DockerWorkspaceJobManager {
        let configuration = WorkspaceToolConfiguration(
            dockerExecutable: root.appendingPathComponent("docker").path,
            image: "test:1", containerName: container, workdir: "/workspace", network: "bridge",
            taskID: "task-1", runID: "run-1",
            mounts: [WorkspaceDockerMount(hostPath: root.path, containerPath: "/workspace", access: "rw", role: "workspace")],
            jobRootHostPath: root.appendingPathComponent("jobs").path, jobRootContainerPath: "/workspace/jobs"
        )
        return DockerWorkspaceJobManager(configuration: configuration, executor: DockerWorkspaceCommandExecutor(configuration: configuration))
    }

    @Test("Reads as not finished once Docker says its container is gone, and as running until then", arguments: [
        ("echo 'Error: No such object' >&2; exit 1", true),
        ("echo true", false),
        ("echo 'Cannot connect to the Docker daemon' >&2; exit 1", false)
    ])
    func jobOfAnEarlierRun(inspect: String, ended: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-ended-job-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/bin/sh
        case "$*" in
          "inspect "*astra-first) \(inspect) ;;
          inspect*) echo true ;;
          *) exit 0 ;;
        esac
        """
        let docker = root.appendingPathComponent("docker")
        try script.write(to: docker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker.path)
        let first = manager(root: root, container: "astra-first")
        let job = first.start(command: "dbt build", timeoutSeconds: nil, label: nil, progressProbe: nil)
        #expect(job.status == .running && job.containerName == "astra-first")
        // Its own run does not doubt it.
        #expect(first.status(jobID: job.jobID).status == .running)

        let later = manager(root: root, container: "astra-second").wait(jobID: job.jobID, timeoutSeconds: 1)

        #expect(later.status == (ended ? .failed : .running))
        #expect((later.message == DockerWorkspaceJobManager.endedWithRunMessage) == ended)
    }
}
