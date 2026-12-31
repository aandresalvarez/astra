import Foundation
import ASTRACore

/// What a file brings, before anything of it is added: the values of its page.
struct CapabilityFilePreview: Identifiable {
    /// Something to know first, in one line and one or two sentences.
    struct Notice: Equatable, Identifiable {
        let id: String
        let title: String
        let message: String
    }

    /// Something that tasks run or reach through it.
    struct Use: Equatable, Identifiable {
        let id: Int
        let title: String
        let detail: String
    }

    /// A text of it that an agent reads.
    struct Reading: Equatable, Identifiable {
        let id: Int
        /// Nil when the title of the page says it.
        let title: String?
        let text: String
    }

    /// One look at the file. The next one has another ID.
    let id = UUID()
    /// Nil for a file that ASTRA cannot read. As the file has it: only the other
    /// values are for the screen.
    let package: PluginPackage?
    let report: CapabilityPackageValidationReport
    /// The version of this Mac that it replaces.
    let replaced: String?
    /// What stops it. The file cannot be added then.
    let blockers: [Notice]
    let warnings: [Notice]
    let uses: [Use]
    let facts: [CapabilityFact]
    /// All that an agent reads.
    let readings: [Reading]

    init(report: CapabilityPackageValidationReport, installed: [PluginPackage]) {
        self.report = report
        let package = report.package
        let replaced = report.issues.contains { $0.code == .packageUpdate }
            ? installed.first { $0.id == package?.id }?.version : nil
        self.package = package
        self.replaced = replaced
        blockers = report.blockers.map { CapabilityFileWords.blocker($0, of: package) }
        warnings = (package.map(CapabilityFileText.hidesSomething) == true ? [CapabilityFileWords.hidden] : [])
            + report.warnings.map { CapabilityFileWords.warning($0, of: package, replaced: replaced) }
        uses = (package.map(CapabilityFileContents.uses) ?? []).enumerated().map {
            Use(id: $0.offset, title: $0.element.title, detail: $0.element.detail)
        }
        facts = Self.facts(of: package, fileName: report.sourceURL?.lastPathComponent ?? "")
        readings = (package.map(CapabilityFileContents.readings) ?? []).enumerated().map {
            Reading(id: $0.offset, title: $0.element.title, text: $0.element.text)
        }
    }

    /// Reads and checks a file. It looks for programs too, so not on the main
    /// actor.
    static func read(_ url: URL) async -> CapabilityFilePreview {
        await Task.detached(priority: .userInitiated) {
            let installed = CapabilityLibrary().installedPackages()
            let report = CapabilityPackageValidator.validateSource(
                at: url, installedPackages: installed, checkPrerequisites: true
            )
            return CapabilityFilePreview(report: report, installed: installed)
        }.value
    }

    func readAgain() async -> CapabilityFilePreview {
        guard let url = report.sourceURL else { return self }
        return await Self.read(url)
    }

    /// Whether adding it does what the person read. A program that was installed
    /// or removed meanwhile changes only a hint.
    func isSame(as other: CapabilityFilePreview) -> Bool {
        func issues(_ file: CapabilityFilePreview) -> [CapabilityPackageValidationIssue] {
            file.report.issues.filter { $0.code != .missingPrerequisite }
        }
        return package == other.package && replaced == other.replaced && issues(self) == issues(other)
    }

    var canAdd: Bool { report.canInstall }

    var name: String {
        [package?.name, report.sourceURL?.lastPathComponent].lazy.compactMap { $0 }
            .map { CapabilityFileText.line($0, limit: CapabilityFileText.nameLimit) }.first { !$0.isEmpty } ?? "A file"
    }

    var detail: String {
        guard let package else { return CapabilityFileWords.origin }
        let line = CapabilityFileText.line(package.description, limit: CapabilityFileText.lineLimit)
        return "\(CapabilityFileWords.origin) · \(line.isEmpty ? "It does not say what it does" : line)"
    }

    /// It asks for an account before tasks can use it.
    var connectsAnAccount: Bool { package?.connectors.contains { !$0.credentialHints.isEmpty } == true }

    private static func facts(of package: PluginPackage?, fileName: String) -> [CapabilityFact] {
        var facts = [CapabilityFact(title: "File", value: CapabilityFileText.command(fileName))]
        if let package {
            let keyed = package.connectors.filter { !$0.credentialHints.isEmpty }
            facts = [
                CapabilityFact(title: "Version", value: CapabilityFileText.command(package.version)),
                CapabilityFact(title: "Includes", value: CapabilityFileWords.includes(package)),
                CapabilityFact(
                    title: "Keys",
                    value: keyed.isEmpty ? "" : CapabilityKeyCopy.summary(serviceTypes: keyed.map(\.serviceType))
                ),
                CapabilityFact(title: "Agents", value: CapabilityImportReviewSheet.worksOnSummary(package)),
                CapabilityFact(title: "Status", value: package.governance.approvalStatus.rawValue.capitalized),
                CapabilityFact(title: "Author, as the file says", value: CapabilityFileText.command(package.author)),
                CapabilityFact(title: "ID", value: CapabilityFileText.command(package.id))
            ] + facts
            if !CapabilityFileText.isWhole(package.name, limit: CapabilityFileText.nameLimit) {
                facts.append(CapabilityFact(title: "Whole name", value: CapabilityFileText.command(package.name)))
            }
        }
        return facts.filter { !$0.value.isEmpty }
    }
}

/// The words of the page of a file. The checks of an import speak to the author
/// of a file; the person who adds it reads these. A check that has no words here
/// keeps its own, so none gets lost.
enum CapabilityFileWords {
    static let origin = "From a file you chose"
    static let add = "Add to ASTRA"
    static let textDetail = "Read it before you add it. Tasks do what it says."
    static let blockersTitle = "This file cannot be added"
    static let warningsTitle = "Before you add it"
    static let usesTitle = "What it uses"
    static let usesDetail = "What tasks can run and reach with it"
    static let changed = "The file, or what is on this Mac, changed after you opened it. Read it again before you add it."
    static func notAdded(_ name: String) -> String {
        "\(name) was not added. The file, or what is on this Mac, changed after you opened it. Choose the file again."
    }
    static let hidden = CapabilityFilePreview.Notice(
        id: "hidden", title: "It has characters that nobody can see",
        message: "They can hide words or turn them around. Where this page shows such a text whole, each one has a code "
            + "in its place, such as ⟨U+202E⟩."
    )

    static func blocker(_ issue: CapabilityPackageValidationIssue, of package: PluginPackage?) -> CapabilityFilePreview.Notice {
        switch issue.code {
        case .malformedJSON, .unreadableFile:
            notice(issue, "ASTRA cannot read this file", issue.message)
        case .duplicatePackageID:
            notice(
                issue, "You have it already",
                "A file can only replace it with a newer version, and never one that comes with ASTRA. " + issue.message
            )
        default:
            notice(issue, issue.title, issue.message)
        }
    }

    static func warning(
        _ issue: CapabilityPackageValidationIssue, of package: PluginPackage?, replaced: String?
    ) -> CapabilityFilePreview.Notice {
        switch issue.code {
        case .packageUpdate:
            guard let replaced, let package else { break }
            return notice(
                issue, "It replaces version \(replaced)",
                "You have version \(replaced), and this file brings \(package.version). "
                    + "The new version needs your review before tasks use it."
            )
        case .missingPrerequisite:
            guard let component = issue.component else { break }
            let hint = package?.prerequisites.first { $0.displayName == component }?.installHint ?? ""
            return notice(
                issue, "This Mac does not have \(component)",
                hint.isEmpty ? "Tasks can use it after you install it." : "Tasks can use it after you install it. \(hint)"
            )
        case .localSourceNormalized:
            return notice(
                issue, "ASTRA cannot check where it comes from",
                "The file names another source. ASTRA treats it as a file of this Mac."
            )
        case .missingGovernance:
            return notice(
                issue, "The file does not say who reviewed it", "ASTRA adds it as a draft, for you to review."
            )
        case .approvalReset:
            return notice(
                issue, "A file cannot approve itself", "ASTRA adds it as a draft, whatever the file says, for you to review."
            )
        case .emptyPayload:
            return notice(
                issue, "It has nothing that tasks can use",
                "There is no text, account, tool, MCP server, browser adapter or template in it."
            )
        default:
            break
        }
        return notice(issue, issue.title, issue.message)
    }

    private static func notice(
        _ issue: CapabilityPackageValidationIssue, _ title: String, _ message: String
    ) -> CapabilityFilePreview.Notice {
        // The checks repeat words of the file.
        CapabilityFilePreview.Notice(
            id: issue.id, title: CapabilityFileText.line(title, limit: CapabilityFileText.nameLimit),
            message: CapabilityFileText.line(message, limit: CapabilityFileText.noticeLimit)
        )
    }

    // MARK: What is inside

    static func includes(_ package: PluginPackage) -> String {
        let parts = [
            CapabilityFact.includes(package),
            CapabilityFact.counted(package.connectors.count, "account"),
            CapabilityFact.counted(package.browserAdapters.count, "browser adapter")
        ]
        let shown = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return shown.isEmpty ? "Nothing that tasks can use" : shown.joined(separator: ", ")
    }
}
