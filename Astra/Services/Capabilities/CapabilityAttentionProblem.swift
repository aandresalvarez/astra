import Foundation
import ASTRACore

/// What a capability needs from the person before tasks can use it.
enum CapabilityNeed: String, Codable, CaseIterable, Sendable {
    case signIn = "sign_in"
    /// A key is missing, or the service refused it.
    case key
    /// The key is saved, but the Keychain does not give it. That is not the
    /// same as a missing key: a locked Keychain opens again by itself.
    case keyUnreadable = "key_unreadable"
    /// A program that the capability runs is not installed.
    case program
    /// Signed in, but the organization has to allow this folder's repository.
    case access
    /// Something else, which only its own words can explain.
    case setup

    /// The state of the capability, and of a task that stopped for it.
    var stateText: String {
        switch self {
        case .signIn: "Needs sign-in"
        case .key: "Needs a key"
        case .keyUnreadable: "ASTRA cannot read the key"
        case .program, .access, .setup: "Needs setup"
        }
    }
}

/// A value the person has to enter again.
struct CapabilityRepairField: Identifiable, Equatable, Sendable {
    let key: String
    let label: String
    /// An e-mail address can be read while it is typed. A key cannot.
    let isSecret: Bool
    var id: String { key }

    init(key: String) {
        self.key = key
        isSecret = !Self.isIdentifier(key)
        label = Self.label(for: key)
    }

    private static func words(of key: String) -> [String] {
        key.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { $0.lowercased() }
    }

    private static func isIdentifier(_ key: String) -> Bool {
        guard let last = words(of: key).last else { return false }
        return ["email", "user", "username", "login"].contains(last)
    }

    /// "JIRA_API_TOKEN" is "Jira API token".
    static func label(for key: String) -> String {
        let shown = words(of: key).map { ["api", "id", "url"].contains($0) ? $0.uppercased() : $0 }
        let text = shown.joined(separator: " ")
        return text.isEmpty ? key : text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// One thing that is broken now. A value with nothing secret in it: it goes
/// into views, and its words can go into a log.
struct CapabilityProblem: Identifiable, Equatable, Sendable {
    let packageID: String
    let capabilityName: String
    let need: CapabilityNeed
    /// Only for a key. A sign-in and a program belong to the Mac.
    var connectionID: UUID?
    var connectionName: String?
    /// The program that is missing, or what the check looked at: "GitHub CLI".
    var subject = ""
    /// What to do, in the words of the capability. For a need without a button
    /// that repairs it.
    var guidance = ""
    /// How to repair it, for a sign-in and for a program.
    var repair: RepairAction?
    var fields: [CapabilityRepairField] = []
    /// The folder whose repository needs access.
    var folder: String?
    /// The check that found it (`CLIPrerequisite.id`).
    var checkID: String?

    /// The same for every capability and workspace that one repair makes well.
    let repairID: String

    var id: String { packageID + "|" + repairID }
    var name: String { connectionName ?? capabilityName }
    var stateText: String { need.stateText }

    init(packageID: String, capabilityName: String, need: CapabilityNeed, repairID: String) {
        self.packageID = packageID
        self.capabilityName = capabilityName
        self.need = need
        self.repairID = repairID
    }
}

extension CapabilityProblem {
    static func keyRepairID(of connection: UUID) -> String { "key:" + connection.uuidString }

    /// Two capabilities that sign in with the same command are repaired by one
    /// sign-in, however each of them checks it.
    static func signInRepairID(_ repair: RepairAction?, fallback: String) -> String {
        "sign-in:" + (repair?.executionCommand ?? fallback)
    }

    static func programRepairID(of binary: String) -> String { "program:" + binary }

    /// A problem of one connection.
    static func ofConnection(
        _ connection: UUID, name: String, need: CapabilityNeed, keys: [String], package: PluginPackage
    ) -> CapabilityProblem {
        var problem = CapabilityProblem(
            packageID: package.id, capabilityName: package.name, need: need, repairID: keyRepairID(of: connection))
        problem.connectionID = connection
        problem.connectionName = name.isEmpty ? package.name : name
        problem.fields = keys.map(CapabilityRepairField.init(key:))
        return problem
    }
}

// MARK: - From a check to a problem

/// What a check says about one prerequisite. The rule of this file: an answer
/// that is not certain never becomes a problem.
enum CapabilityFinding: Equatable {
    case works
    case problem(CapabilityProblem)
    /// The check gave no answer: too slow, cancelled, offline. What was known
    /// before stays.
    case noAnswer
}

enum CapabilityAttentionRules {
    /// - Parameter isOnline: false makes every "signed out" uncertain. The CLIs
    ///   ask their service, and some say "not valid" when they cannot reach it.
    static func finding(
        for prerequisite: CLIPrerequisite,
        component: PluginComponent,
        status: HealthStatus?,
        package: PluginPackage,
        folder: String,
        isOnline: Bool
    ) -> CapabilityFinding {
        func problem(_ need: CapabilityNeed, _ repairID: String, repair: RepairAction? = nil) -> CapabilityFinding {
            var problem = CapabilityProblem(
                packageID: package.id, capabilityName: package.name, need: need, repairID: repairID)
            problem.subject = prerequisite.displayName
            problem.checkID = prerequisite.id
            problem.repair = repair
            problem.guidance = repair?.detail ?? ""
            if need == .access { problem.folder = folder }
            return .problem(problem)
        }

        switch status {
        case .healthy, .notChecked, nil:
            return .works
        case .unverified, .unresponsive:
            return .noAnswer
        case .missingBinary:
            let repair = RepairAction.from(component, status: .missingBinary)
            return problem(.program, CapabilityProblem.programRepairID(of: prerequisite.binary), repair: repair)
        case .authorizationRequired(let detail, _):
            guard isOnline, !soundsUnreachable(detail) else { return .noAnswer }
            return problem(.access, "access:" + prerequisite.binary + ":" + folder)
        case .unauthenticated(let detail):
            guard isOnline, !soundsUnreachable(detail) else { return .noAnswer }
            let repair = status.flatMap { RepairAction.from(component, status: $0) }
            guard repair?.verb == "Sign in", repair?.executionCommand != nil else {
                // Not every failed check is about an account: Docker Desktop
                // that is not open looks the same.
                return problem(.setup, "check:" + prerequisite.id, repair: repair)
            }
            return problem(
                .signIn, CapabilityProblem.signInRepairID(repair, fallback: prerequisite.binary), repair: repair)
        }
    }

    /// Whether this check is about an account. A capability gives its sign-in
    /// also with the check that only finds the program, and that one passes
    /// when nobody is signed in.
    static func asksForAccount(_ prerequisite: CLIPrerequisite) -> Bool {
        prerequisite.contextualCheck != nil || prerequisite.semantic == .stdoutNonEmpty
            || prerequisite.livenessArgs.contains { $0.localizedCaseInsensitiveContains("auth") }
    }

    /// `PreflightCache` says "signed out" for each sign-in check that failed,
    /// also when the check never got an answer. Its words still tell.
    static func soundsUnreachable(_ detail: String) -> Bool {
        let detail = detail.lowercased()
        return unreachableWords.contains { detail.contains($0) }
    }

    private static let unreachableWords = [
        "timed out", "timeout", "cancelled", "canceled", "deadline exceeded",
        "error connecting", "could not connect", "failed to connect", "connection refused", "connection reset",
        "could not resolve", "no such host", "network", "offline", "unreachable", "temporary failure",
        "tls handshake", "nameresolutionerror", "max retries exceeded"
    ]

    /// The one problem of a capability that belongs to the Mac. The checks come
    /// in the order they depend on each other, so the first one that fails is
    /// the one to repair.
    ///
    /// - Parameter known: the answer before this one.
    static func problem(findings: [(checkID: String, finding: CapabilityFinding)], known: CapabilityProblem?) -> CapabilityProblem? {
        for (checkID, finding) in findings {
            switch finding {
            case .works:
                continue
            case .problem(let problem):
                return problem
            case .noAnswer:
                if let known, known.checkID == checkID { return known }
            }
        }
        return nil
    }
}

extension CapabilityAttentionRules {
    /// The problem of one connection. A key that the Keychain does not give is
    /// only that; it is not missing, and nothing says that it is wrong.
    static func keyNeed(
        required: Set<String>, missing: [String], unreadable: [String], isRefused: Bool
    ) -> (need: CapabilityNeed, keys: [String])? {
        let missing = missing.filter(required.contains)
        if !missing.isEmpty { return (.key, missing) }
        let unreadable = unreadable.filter(required.contains)
        if !unreadable.isEmpty { return (.keyUnreadable, unreadable) }
        guard isRefused else { return nil }
        // The e-mail address of a refused pair is almost never the wrong half.
        let secrets = required.sorted().filter { CapabilityRepairField(key: $0).isSecret }
        return (.key, secrets.isEmpty ? required.sorted() : secrets)
    }
}
