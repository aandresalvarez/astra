import Foundation
import ASTRACore

/// How a failed `gh pr list` lookup should affect future polling.
enum GitPullRequestLookupFailureKind: Equatable, Sendable {
    /// The credential itself was rejected — SAML SSO enforcement, HTTP 401, a
    /// signed-out `gh`. No amount of retrying succeeds until the user
    /// re-authorizes, so polling must stop.
    case authorization(String)
    /// `gh` knows none of the checkout's remotes. Usually it is simply not on
    /// GitHub; it can also be an Enterprise server the user never signed in to.
    case noKnownGitHubHost
    /// Everything else: connection resets, DNS/TCP timeouts, unreadable output.
    /// The next poll may well succeed, so polling must continue.
    case transient

    /// Classifies the verbatim `gh` stderr that `GitService` wraps into
    /// `GitHubPullRequestLookupResult.unavailable`. Reuses the shared
    /// `GitHubCLIError` matchers so the panel, the capability probe and the
    /// repair coordinator all agree on what "auth failure" means.
    static func classify(_ detail: String) -> GitPullRequestLookupFailureKind {
        if GitHubCLIError.saysNoKnownGitHubHost(detail) { return .noKnownGitHubHost }
        let error = GitHubCLIError.classify(detail)
        switch error {
        case .authorizationRequired, .notAuthenticated:
            return .authorization(error.localizedDescription)
        case .notInstalled, .commandFailed:
            return .transient
        }
    }
}

/// Suppresses polled pull-request lookups for a (branch, repository) pair whose
/// last `gh pr list` failed on authorization.
///
/// The repository panel refreshes every 30s behind a 60s time throttle, so an
/// unauthorized credential used to re-spawn the same doomed ~0.9s subprocess
/// every 60–90s indefinitely — 524 identical SAML failures over 11.2 hours in
/// one recorded session. Only auth-class failures open the breaker; transient
/// network errors stay retryable so a real open pull request is never hidden
/// behind a stale "no PR" state.
struct GitPullRequestLookupBreaker: Equatable, Sendable {
    /// How long a rejected credential is trusted to stay rejected. Long enough
    /// that an unattended panel stops polling, short enough that a user who
    /// fixed access elsewhere recovers without touching the panel.
    static let authCooldown: TimeInterval = 900
    /// Foregrounding re-probes only once the breaker has been open this long,
    /// so frequent app switching cannot turn a paused poll back into a busy one.
    static let foregroundRearmDelay: TimeInterval = 60

    /// The polled lookup's normal minimum gap.
    static let basePollInterval: TimeInterval = 60
    /// Ceiling for the network-failure backoff, matching `authCooldown`.
    static let maxTransientPollInterval: TimeInterval = 900

    private(set) var openedAt: Date?
    private(set) var reason: String?
    private(set) var branch: String?
    private(set) var repoPath: String?
    /// Lookups in a row that did not reach GitHub and may still do so later.
    private(set) var consecutiveTransientFailures = 0
    /// What the latest lookup failed on; nil once one succeeds.
    private(set) var lastFailure: GitPullRequestLookupFailureKind?

    /// Minimum gap before the next polled lookup. A network failure keeps
    /// polling alive, but backs off: one offline laptop ran `gh pr list` every
    /// 60–90 s for 12.5 hours, 528 identical "error connecting to
    /// api.github.com" failures. Doubles from the second failure and caps at
    /// 15 minutes; any answer, a branch change, or foregrounding resets it.
    var pollInterval: TimeInterval {
        guard consecutiveTransientFailures > 1 else { return Self.basePollInterval }
        let doublings = Double(min(consecutiveTransientFailures - 1, 4))
        return min(Self.basePollInterval * pow(2, doublings), Self.maxTransientPollInterval)
    }

    var isOpen: Bool { openedAt != nil }

    /// True when a polled lookup for this exact branch and repository should be
    /// skipped. A different branch or repository always probes: the breaker
    /// records where the failure happened, not a global outage.
    func shouldSkip(branch: String, repoPath: String, now: Date = Date()) -> Bool {
        guard let openedAt, self.branch == branch, self.repoPath == repoPath else { return false }
        return now.timeIntervalSince(openedAt) < Self.authCooldown
    }

    /// Records a failed lookup and reports how it was classified. A failed
    /// half-open probe re-stamps `openedAt`, so the cooldown restarts instead of
    /// letting every subsequent poll through.
    @discardableResult
    mutating func recordFailure(
        detail: String,
        branch: String,
        repoPath: String,
        now: Date = Date()
    ) -> GitPullRequestLookupFailureKind {
        let kind = GitPullRequestLookupFailureKind.classify(detail)
        switch kind {
        case let .authorization(message):
            openedAt = now
            reason = message
            self.branch = branch
            self.repoPath = repoPath
        case .transient, .noKnownGitHubHost:
            // A remote or a sign-in can still be added, so this checkout is
            // asked about again too, at the same widening gap.
            let failures = consecutiveTransientFailures + 1
            reset()
            consecutiveTransientFailures = failures
        }
        lastFailure = kind
        return kind
    }

    mutating func recordSuccess() {
        reset()
    }

    /// Re-probes on app activation or panel re-appearance, the strongest
    /// *ambient* signal that the user just authorized in the browser. The
    /// delay keeps app-switching (or a panel that comes and goes) from turning a paused poll
    /// back into the 90s failure poll this breaker exists to stop.
    mutating func rearmAfterForeground(now: Date = Date()) {
        // Coming back is also the moment a dropped network most likely
        // returned, so the next poll goes at the normal pace.
        consecutiveTransientFailures = 0
        guard let openedAt, now.timeIntervalSince(openedAt) >= Self.foregroundRearmDelay else { return }
        reset()
    }

    /// True when a repaired GitHub repository access covers the checkout this
    /// breaker is holding open. The repair of a capability covers the workspace root
    /// while the panel may be polling a nested repository or a worktree under
    /// it, so an ancestor (or descendant) directory counts as the same repair.
    func coversRepairedDirectory(_ directory: String) -> Bool {
        guard let repoPath else { return false }
        let repaired = WorkspacePathPresentation.standardizedPath(directory)
        let held = WorkspacePathPresentation.standardizedPath(repoPath)
        guard !repaired.isEmpty, !held.isEmpty else { return false }
        return repaired == held
            || held.hasPrefix(repaired + "/")
            || repaired.hasPrefix(held + "/")
    }

    mutating func reset() {
        openedAt = nil
        reason = nil
        branch = nil
        repoPath = nil
        consecutiveTransientFailures = 0
        lastFailure = nil
    }

    #if DEBUG
    /// Ages an open breaker so tests can drive `rearmAfterForeground` through
    /// the production call sites instead of sleeping out `foregroundRearmDelay`.
    mutating func backdateOpenedAtForTesting(by interval: TimeInterval) {
        guard let openedAt else { return }
        self.openedAt = openedAt.addingTimeInterval(-interval)
    }
    #endif
}
