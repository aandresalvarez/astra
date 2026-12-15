import Foundation

/// A remote monotonic reference, never a comparison of two wall clocks.
/// Adding the LOCAL allowance remaining after receiving this sample to the
/// earlier remote instant is conservative: transit can only shorten the job.
public enum RemoteWorkspaceJobClock {
    static let domain = "posix-clock-monotonic-v1"
    enum ReservationError: LocalizedError {
        case alreadyExists
        case hostRefused(String)
        var errorDescription: String? {
            switch self {
            case .alreadyExists: return "The remote job directory already exists. No command was launched."
            case .hostRefused(let reason): return "The host refused the launch: \(reason) No command was launched."
            }
        }
    }

    // Python <3.10 on macOS makes time.monotonic() process-relative. The
    // explicitly selected POSIX clock has one epoch across SSH processes.
    static let pythonSource = """
    def monotonic_now():
        return time.clock_gettime(time.CLOCK_MONOTONIC)
    """

    public struct Reference: Codable, Equatable, Sendable {
        public let bootID: String
        public let deadline: TimeInterval
        public let clockDomain: String?
        public init(bootID: String, deadline: TimeInterval) {
            self.bootID = bootID; self.deadline = deadline
            self.clockDomain = RemoteWorkspaceJobClock.domain
        }
    }

    static let script = #"""
python3 - <<'ASTRA_CLOCK_PY'
import json, pathlib, subprocess, time
"""# + "\n" + pythonSource + "\n" + #"""
try:
    boot = pathlib.Path('/proc/sys/kernel/random/boot_id').read_text().strip()
except OSError:
    boot = subprocess.check_output(['sysctl', '-n', 'kern.boottime'], text=True).strip()
print(json.dumps({'astra_clock': 2, 'clock_domain': '\#(domain)', 'boot_id': boot, 'monotonic': monotonic_now()}))
ASTRA_CLOCK_PY
"""#

    static func sample(_ transport: RemoteWorkspaceJobTransport, connection: RemoteWorkspaceJobConnection,
                       registering job: RemoteWorkspaceJobRecord? = nil) throws -> (bootID: String, monotonic: TimeInterval) {
        let preparation = job.map {
            RemoteWorkspaceJobScripts.pythonRequirement + "\n"
                + RemoteWorkspaceJobLaunchTicket.operation("reserve", jobID: $0.jobID, nonce: $0.launchNonce ?? "")
        } ?? ""
        let result = transport.run(connection: connection, script: "set -e\n" + preparation + "\n" + script, timeoutSeconds: 30)
        // The requirement runs before the reservation: nothing was written.
        if job != nil, !result.isTransportFailure, result.exitCode == RemoteWorkspaceJobScripts.unwritableRootExitCode,
           let reason = RemoteWorkspaceJobManager.scriptError(in: result.stdout) {
            throw ReservationError.hostRefused(reason)
        }
        if let job, !result.isTransportFailure, result.exitCode == RemoteWorkspaceJobScripts.existingJobExitCode,
           result.stdout.split(separator: "\n").contains(Substring("astra_reservation_exists=" + job.jobID)) {
            throw ReservationError.alreadyExists
        }
        guard !result.timedOut, result.exitCode == 0, result.stdout.utf8.count < 8192,
              let object = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
              object["astra_clock"] as? Int == 2, object["clock_domain"] as? String == domain,
              let boot = object["boot_id"] as? String, !boot.isEmpty, boot.count < 4096,
              let clock = object["monotonic"] as? Double, clock.isFinite, clock > 0 else {
            throw RemoteWorkspaceJobError.invalidArgument("The SSH host's monotonic clock and boot identity could not be verified. No command was launched.")
        }
        return (boot, clock)
    }
}
