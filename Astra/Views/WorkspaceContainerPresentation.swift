import Foundation
import ASTRACore

/// What the Environment box says about containers: one row, and one more when
/// something is wrong. Nil when nothing defines a container.
struct WorkspaceContainerPresentation: Equatable {
    struct Option: Identifiable, Equatable {
        static let hostID = "host"
        var id: String
        var title: String
        var isSelected: Bool
    }

    /// One fact of the expanded row.
    struct Detail: Identifiable, Equatable {
        enum Verb: Equatable {
            case connectGoogleCloud
            case disconnectGoogleCloud
            case rebuildImage

            var title: String {
                switch self {
                case .connectGoogleCloud: "Connect"
                case .disconnectGoogleCloud: "Disconnect"
                case .rebuildImage: "Rebuild"
                }
            }
        }

        var id: String { key + value }
        var key: String
        var value: String
        /// Shown below, for something that needs a sentence.
        var note: String?
        var help: String?
        var verb: Verb?
        /// Values the person can pick instead.
        var choices: [String] = []
    }

    enum Fix: Equatable {
        case startDocker
        case signInToGoogleCloud
        case retry

        var title: String {
            switch self {
            case .startDocker: "Start Docker"
            case .signInToGoogleCloud: "Sign in to Google Cloud"
            case .retry: "Retry"
            }
        }
    }

    struct Problem: Equatable {
        var title: String
        var fix: Fix
        /// The fix is under way, so the title says what is happening.
        var isFixing = false
        /// The whole reason: the row's tooltip, and text in the expanded row.
        var detail: String
    }

    var title: String
    var value: String
    var isContainer: Bool
    var isWorking: Bool
    var help: String
    /// Empty when there is nothing to choose.
    var options: [Option]
    var details: [Detail]
    var problem: Problem?

    // MARK: - Words

    static func suffix(_ state: WorkspaceContainerPreparer.State?) -> String? {
        switch state {
        case .building: "Building…"
        case .downloading: "Downloading…"
        case .ready: "Ready"
        case .failed, .noDocker, nil: nil
        }
    }

    static func problem(
        _ state: WorkspaceContainerPreparer.State?, dockerStart: WorkspaceContainerPreparer.DockerStart, builds: Bool
    ) -> Problem? {
        switch state {
        case .noDocker(let trouble):
            switch trouble {
            case .notAnswering where dockerStart == .starting:
                return Problem(title: "Starting Docker…", fix: .startDocker, isFixing: true, detail: "Docker can take a minute to answer.")
            case .notAnswering where dockerStart == .failed:
                return Problem(title: "Docker did not start", fix: .retry,
                               detail: "Open the program that provides Docker on this Mac, then try again.\n\(trouble.detail)")
            case .notAnswering:
                return Problem(title: "Docker is not running", fix: .startDocker, detail: trouble.detail)
            case .notInstalled:
                return Problem(title: "Docker is not installed", fix: .retry, detail: trouble.detail)
            case .remote:
                return Problem(title: "Docker is on another computer", fix: .retry, detail: trouble.detail)
            }
        case .failed(let problem):
            let title = switch problem {
            case .imageUnavailable: builds ? "The image did not build" : "The image did not download"
            case .noShell: "The image has no shell"
            case .setupFailed: "The project's setup failed"
            case .docker, .containerMissing, .serviceUnavailable, .cancelled, .credentialRefused: "The container did not start"
            }
            return Problem(title: title, fix: .retry, detail: problem.localizedDescription)
        case .building, .downloading, .ready, nil:
            return nil
        }
    }
}
