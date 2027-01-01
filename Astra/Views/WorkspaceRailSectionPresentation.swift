import Foundation

/// What the Details column of a task shows of its branch, its remote jobs and
/// its outputs, from plain facts. Absence is not a state: a row exists when
/// there is something behind it.
///
/// It owns no state and imports no UI, so a test can pin every rule.
enum WorkspaceRailSectionPresentation {

    // MARK: - Facts (inputs)

    struct EnvironmentFacts: Equatable {
        var branch: String? = nil
        var changedFileCount: Int = 0
        var aheadCount: Int = 0
        /// Readiness is supplied by WorkspaceGitViewModel, not inferred from counts.
        var canStartPullRequest: Bool = false
        /// A label for the open pull request (`#552 · draft`), when one exists.
        var openPullRequestLabel: String? = nil
    }

    /// Where an output opens when tapped: the shelf that renders its kind.
    enum OutputDestination: Equatable, Sendable {
        case files
        case browser
        case query
        case none

        var systemImage: String {
            switch self {
            case .files: "doc.text"
            case .browser: "globe"
            case .query: "tablecells"
            case .none: "doc"
            }
        }
    }

    /// One file the task produced, newest first as given. Inputs the user
    /// attached are not outputs and never reach this list.
    struct OutputFile: Equatable, Identifiable, Sendable {
        var path: String
        var destination: OutputDestination = .files

        var id: String { path }
    }

    /// Each path once. The whole-list work is done here, where the facts are
    /// read: on a task with 30,000 output files, deduplicating them and
    /// counting their names in a view body kept the main thread busy for
    /// seconds at a time.
    struct OutputFacts: Equatable, Sendable {
        let files: [OutputFile]
        /// The basenames shared by two or more of `files`.
        let duplicateNames: Set<String>

        init(files: [OutputFile] = []) {
            var seen = Set<String>()
            self.files = files.filter { !$0.path.isEmpty && seen.insert($0.path).inserted }
            duplicateNames = WorkspaceRailSectionPresentation.duplicateBasenames(self.files.map(\.path))
        }
    }

    /// One SSH job the task registered. The status text is the job record's
    /// own; a status is never derived here.
    struct RemoteJob: Equatable, Identifiable, Sendable {
        var id: String
        var label: String
        var status: String
        /// Finished or fenced: ASTRA checks it again only on Refresh.
        var isSettled = false
    }

    struct RemoteJobFacts: Equatable, Sendable {
        var jobs: [RemoteJob] = []
        /// The last check failed. Shown even when no job could be listed.
        var checkFailed = false
    }

    // MARK: - Rows

    enum RowKind: Hashable {
        case remoteJob(id: String)
        /// A failed check that listed no job, so the failure has a row to live on.
        case remoteJobsCheckFailed
    }

    struct Row: Equatable, Identifiable {
        var id: RowKind { kind }
        var kind: RowKind
        var systemImage: String
        var title: String
        /// Trailing value on the same line (`Running`).
        var value: String? = nil
    }

    // MARK: - Git

    static let commitAndPushAction = "Commit & push"
    static let pushAction = "Push"
    static let createPullRequestAction = "Create PR"

    /// The steps that are left for the branch, most useful first. A clean,
    /// published branch can still create a PR. An existing PR is a row, so it
    /// needs no step when no commit or push remains.
    static func footerActions(_ facts: EnvironmentFacts) -> [String] {
        guard facts.branch != nil else { return [] }
        var actions: [String] = []
        if facts.changedFileCount > 0 {
            actions.append(commitAndPushAction)
        } else if facts.aheadCount > 0 {
            actions.append(pushAction)
        }
        if facts.openPullRequestLabel == nil, !actions.isEmpty || facts.canStartPullRequest {
            actions.append(createPullRequestAction)
        }
        return actions
    }

    // MARK: - Remote jobs

    /// One row per job, oldest first as the journal lists them. None until the
    /// task registers a job (or a check fails).
    static func remoteJobRows(_ facts: RemoteJobFacts) -> [Row] {
        if facts.jobs.isEmpty, facts.checkFailed {
            return [Row(kind: .remoteJobsCheckFailed, systemImage: "network", title: "Last check failed")]
        }
        return facts.jobs.map { job in
            Row(kind: .remoteJob(id: job.id), systemImage: "terminal", title: job.label, value: job.status)
        }
    }

    // MARK: - Outputs

    /// Basenames that appear more than once (case-insensitive), so those rows
    /// can lead with their parent folder.
    private static func duplicateBasenames(_ paths: [String]) -> Set<String> {
        var counts: [String: Int] = [:]
        for path in paths {
            counts[lastPathComponent(path).lowercased(), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.map(\.key))
    }

    static func outputDisplayName(_ path: String, duplicateBasenames: Set<String>) -> String {
        let components = path.split(separator: "/").map(String.init)
        guard let basename = components.last else { return path }
        guard duplicateBasenames.contains(basename.lowercased()), components.count > 1 else { return basename }
        return components[components.count - 2] + "/" + basename
    }

    private static func lastPathComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    // MARK: - Density

    /// One-line rows of the Details column.
    enum Layout {
        static let rowTitleFontSize: CGFloat = 13
        static let rowValueFontSize: CGFloat = 12
        static let rowHeight: CGFloat = 30
        static let leadingIconFontSize: CGFloat = 13
    }
}
