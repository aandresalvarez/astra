import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

private func makeDeliverableVerificationContainer() throws -> ModelContainer {
    let schema = ASTRASchema.current
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, migrationPlan: ASTRAMigrationPlan.self, configurations: [config])
}

@Suite("Task deliverable verification")
@MainActor
struct TaskDeliverableVerificationServiceTests {
    @Test("valid standalone HTML with checked JavaScript reaches syntax verified")
    func validHTMLWithJavaScriptReachesSyntaxVerified() async throws {
        let fixture = try makeFixture(goal: "create a web page with html and javascript")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let html = """
        <!doctype html>
        <html>
        <body>
        <h1>Demo</h1>
        <script>
        function solve() { return true; }
        </script>
        </body>
        </html>
        """
        try html.write(
            toFile: (fixture.folder as NSString).appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(result.canComplete)
        #expect(result.status == "passed")
        #expect(result.level == .syntaxVerified)
        #expect(TaskCompletionPolicy.decide(deliverableVerification: result).canComplete)
        #expect(result.checks.contains { $0.id.hasPrefix("javascript.syntax") && $0.status == .passed })
    }

    /// FSEvents can deliver a file's event late, or never; the list kept from
    /// those events is then wrong. The verdict must come from the folder.
    @Test("A missed file event cannot change the verification result")
    func missedEventCannotChangeTheVerdict() async throws {
        let fixture = try makeFixture(goal: "create a web page with html and javascript")
        defer {
            TaskFolderInventory.shared.forget(fixture.folder)
            try? FileManager.default.removeItem(atPath: fixture.root)
        }
        // Sorts after the page: verification inspects the first files only.
        let bulk = URL(fileURLWithPath: fixture.folder).appendingPathComponent("zbulk", isDirectory: true)
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<TaskFolderInventory.shared.minimumWatchedFileCount {
            try Data("b".utf8).write(to: bulk.appendingPathComponent("f\(index).txt"))
        }
        let folder = fixture.folder
        func inventoryRead() -> [TaskGeneratedFileEntry] {
            TaskFolderInventory.shared.entries(in: folder, fileManager: .default, isCancelled: { false }) ?? []
        }
        try "<!doctype html><html><body><script>function broken( { }</script></body></html>".write(
            toFile: (folder as NSString).appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        _ = inventoryRead()
        _ = inventoryRead()
        #expect(TaskFolderInventory.shared.isWatchingForTesting(folder))
        // Past the window in which recent writes are re-read on every read.
        try await Task.sleep(for: .milliseconds(1_300))
        let kept = inventoryRead()
        #expect(kept.contains { $0.path.hasSuffix("/index.html") })
        // As an event FSEvents never delivered would leave it.
        TaskFolderInventory.shared.overwriteKeptListForTesting(folder, kept.filter { !$0.path.hasSuffix("/index.html") })
        #expect(!inventoryRead().contains { $0.path.hasSuffix("/index.html") }, "the kept list misses it")

        // The run wrote the page: it closes after the setup above.
        fixture.run.completedAt = Date()

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(
                checkJavaScriptSyntax: { _, _, _ in .failed("Unexpected token") }
            )
        )

        #expect(result.status == "failed")
        #expect(result.level == .failed)
        #expect(result.checks.contains { $0.id.hasPrefix("javascript.syntax") && $0.status == .failed })
    }

    @Test("invalid JavaScript hard blocks completion")
    func invalidJavaScriptHardBlocksCompletion() async throws {
        let fixture = try makeFixture(goal: "create a web page with html and javascript")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let html = """
        <!doctype html>
        <html><body><script>function broken( { return true; }</script></body></html>
        """
        try html.write(
            toFile: (fixture.folder as NSString).appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(
                checkJavaScriptSyntax: { _, _, _ in .failed("Unexpected token") }
            )
        )

        #expect(!result.canComplete)
        #expect(result.status == "failed")
        #expect(result.level == .failed)
        let decision = TaskCompletionPolicy.decide(deliverableVerification: result)
        #expect(decision.shouldBlockCompletion)
        #expect(decision.stopReason == "deliverable_verification_failed")
        #expect(result.userVisibleFailureMessage.contains("failed deterministic verification"))
    }

    @Test("unavailable JavaScript checker requests review instead of failing task")
    func unavailableJavaScriptCheckerRequestsReview() async throws {
        let fixture = try makeFixture(goal: "create a web page with html and javascript")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let html = """
        <!doctype html>
        <html><body><script>function ok() { return true; }</script></body></html>
        """
        try html.write(
            toFile: (fixture.folder as NSString).appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(
                checkJavaScriptSyntax: { _, _, _ in .unavailable("JavaScript checker unavailable") }
            )
        )

        #expect(result.canComplete)
        #expect(result.status == "review_needed")
        #expect(result.requiresHumanReview)
        #expect(result.level == .needsHumanReview)
        #expect(result.checks.contains { $0.id.hasPrefix("javascript.syntax") && $0.status == .warning })
    }

    @Test("a run deleted while its folder is read is verified no further")
    func deletedRunStopsVerification() async throws {
        let fixture = try makeFixture(goal: "create a json file named config.json")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let context = try #require(fixture.run.modelContext)
        context.delete(fixture.run)

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(result.status == "skipped")
        #expect(!result.canComplete)
    }

    @Test("missing required artifact stays a hard blocker")
    func missingRequiredArtifactHardBlocks() async throws {
        let fixture = try makeFixture(goal: "create a json file named config.json")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(!result.canComplete)
        #expect(result.level == .noArtifact)
        #expect(result.status == "failed")
        let decision = TaskCompletionPolicy.decide(deliverableVerification: result)
        #expect(decision.shouldBlockCompletion)
        #expect(decision.stopReason == "no_usable_result")
        #expect(result.checks.contains { $0.id == "artifact.discovery" && $0.status == .failed })
    }

    @Test("named deliverable list without action words hard blocks when missing")
    func namedDeliverableListWithoutActionWordsHardBlocksWhenMissing() async throws {
        let fixture = try makeFixture(goal: """
        Final deliverables:
        - ./results.txt
        """)
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(!result.canComplete)
        #expect(result.status == "failed")
        #expect(result.level == .noArtifact)
        #expect(result.summary.contains("Missing explicitly requested deliverable file: results.txt."))
        #expect(!result.summary.contains("standalone file artifact"))
        #expect(result.checks.contains { check in
            check.id == "artifact.required_files"
                && check.status == .failed
                && check.summary.contains("results.txt")
        })
        let decision = TaskCompletionPolicy.decide(deliverableVerification: result)
        #expect(decision.shouldBlockCompletion)
        #expect(decision.stopReason == "no_usable_result")
    }

    @Test("A file a command only reads is not a requested deliverable", arguments: [
        "Run this command exactly once and show me its output: cat /version /lock.txt; pwd; uname -s",
        "Run this command exactly once and show me its output: `cat /version /lock.txt`",
        "Run head -n 5 /srv/data.csv and paste the output here.",
        "What is the output of grep TODO /srv/notes.txt?",
        "Run python /srv/generate.py and paste the output.",
        "Run `dbt build --select x.sql --vars vars.yml` and paste the output.",
        "Execute:\n```bash\npython build.py\ncat /lock.txt\n```\nPaste the output.",
        "Read /srv/lock.txt and output its first line."
    ])
    func fileACommandReadsIsNotRequired(goal: String) async throws {
        let fixture = try makeFixture(goal: goal)
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let result = await TaskDeliverableVerificationService.evaluate(task: fixture.task, run: fixture.run)

        #expect(TaskDeliverableExpectation.requiredOutputFilenames(fixture.task).isEmpty)
        #expect(result.profile == .notRequired)
        #expect(result.canComplete, "\(result.summary)")
        #expect(!TaskCompletionPolicy.decide(deliverableVerification: result).shouldBlockCompletion)
    }

    @Test("A file the request asks for is still required beside a command", arguments: [
        "Run cat /srv/lock.txt and save it as report.md",
        "Output: report.md",
        "Run python /srv/script.py, then write the output to report.md.",
        "Run `cat /srv/lock.txt` and paste the output.\nDeliverables:\n- report.md",
        "Run python /srv/script.py --output report.md",
        "Read /srv/lock.txt and create report.md"
    ])
    func requestedFileStaysRequiredBesideACommand(goal: String) async throws {
        let fixture = try makeFixture(goal: goal)
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let result = await TaskDeliverableVerificationService.evaluate(task: fixture.task, run: fixture.run)

        #expect(TaskDeliverableExpectation.requiredOutputFilenames(fixture.task) == ["report.md"])
        #expect(!result.canComplete)
        #expect(result.summary.contains("Missing explicitly requested deliverable file: report.md."))
    }

    @Test("invalid JSON hard blocks completion")
    func invalidJSONHardBlocksCompletion() async throws {
        let fixture = try makeFixture(goal: "create a json file named config.json")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "{ invalid".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("config.json"),
            atomically: true,
            encoding: .utf8
        )

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run
        )

        #expect(!result.canComplete)
        #expect(result.level == .failed)
        let decision = TaskCompletionPolicy.decide(deliverableVerification: result)
        #expect(decision.shouldBlockCompletion)
        #expect(decision.stopReason == "deliverable_verification_failed")
        #expect(result.checks.contains { $0.id == "json.syntax" && $0.status == .failed })
    }

    @Test("generic artifact can complete but records human review need")
    func genericArtifactRequiresHumanReview() async throws {
        let fixture = try makeFixture(goal: "create a binary artifact file")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try Data([0x00, 0x01, 0x02]).write(
            to: URL(fileURLWithPath: fixture.folder).appendingPathComponent("artifact.bin")
        )

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run
        )

        #expect(result.canComplete)
        #expect(result.status == "review_needed")
        #expect(result.requiresHumanReview)
        #expect(result.level == .needsHumanReview)
        #expect(TaskCompletionPolicy.decide(deliverableVerification: result).canComplete)
    }

    @Test("verification accepts workspace-root artifacts recorded as run file changes")
    func verificationAcceptsWorkspaceRootArtifactsRecordedAsRunFileChanges() async throws {
        let fixture = try makeFixture(goal: """
        Complete this small filesystem task.
        Create these final deliverables in the current working directory:
        - ./word_counter.py
        - ./sample.txt
        - ./results.txt
        """)
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let wordCounter = (fixture.root as NSString).appendingPathComponent("word_counter.py")
        let sample = (fixture.root as NSString).appendingPathComponent("sample.txt")
        let results = (fixture.root as NSString).appendingPathComponent("results.txt")

        try """
        import sys
        from collections import Counter
        text = open(sys.argv[1]).read().lower().split()
        for word, count in Counter(text).most_common(5):
            print(f"{word}: {count}")
        """.write(toFile: wordCounter, atomically: true, encoding: .utf8)
        try "alpha beta alpha gamma".write(toFile: sample, atomically: true, encoding: .utf8)
        try "alpha: 2\nbeta: 1".write(toFile: results, atomically: true, encoding: .utf8)

        for path in [wordCounter, sample, results] {
            fixture.run.appendFileChange(StoredFileChange(
                path: path,
                changeType: StoredFileChangeKind.write.rawValue,
                content: try String(contentsOfFile: path, encoding: .utf8),
                oldString: nil,
                newString: nil,
                timestamp: Date()
            ))
        }

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: .init(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(result.canComplete)
        #expect(result.status != "failed")
        #expect(result.evidencePaths.contains { $0.hasSuffix("word_counter.py") })
        #expect(result.evidencePaths.contains { $0.hasSuffix("sample.txt") })
        #expect(result.evidencePaths.contains { $0.hasSuffix("results.txt") })
        #expect(result.checks.contains { check in
            check.id == "artifact.required_files" && check.status == .passed
        })
    }

    @Test("verification discovers deliverables in the admitted execution root")
    func verificationUsesExecutionRootOverride() async throws {
        let fixture = try makeFixture(goal: "create a json file named config.json")
        let executionRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-deliverable-execution-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(atPath: fixture.root)
            try? FileManager.default.removeItem(at: executionRoot)
        }
        try FileManager.default.createDirectory(at: executionRoot, withIntermediateDirectories: true)
        let config = executionRoot.appendingPathComponent("config.json")
        try #"{"ready":true}"#.write(to: config, atomically: true, encoding: .utf8)
        fixture.run.appendFileChange(StoredFileChange(
            path: config.path,
            changeType: StoredFileChangeKind.write.rawValue,
            content: #"{"ready":true}"#,
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            workspacePath: executionRoot.path
        )

        #expect(result.canComplete)
        #expect(result.status == "passed")
        #expect(result.evidencePaths.contains(config.path))
    }

    @Test("missing explicitly requested deliverable file hard blocks completion")
    func missingExplicitlyRequestedDeliverableFileHardBlocksCompletion() async throws {
        let fixture = try makeFixture(goal: """
        Complete this small filesystem task.
        Create these final deliverables in the current working directory:
        - ./word_counter.py
        - ./sample.txt
        - ./results.txt
        """)
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let wordCounter = (fixture.root as NSString).appendingPathComponent("word_counter.py")
        let sample = (fixture.root as NSString).appendingPathComponent("sample.txt")

        try """
        import sys
        print(open(sys.argv[1]).read())
        """.write(toFile: wordCounter, atomically: true, encoding: .utf8)
        try "alpha beta alpha gamma".write(toFile: sample, atomically: true, encoding: .utf8)

        for path in [wordCounter, sample] {
            fixture.run.appendFileChange(StoredFileChange(
                path: path,
                changeType: StoredFileChangeKind.write.rawValue,
                content: try String(contentsOfFile: path, encoding: .utf8),
                oldString: nil,
                newString: nil,
                timestamp: Date()
            ))
        }

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: .init(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(!result.canComplete)
        #expect(result.status == "failed")
        #expect(result.level == .failed)
        #expect(result.evidencePaths.contains { $0.hasSuffix("word_counter.py") })
        #expect(result.evidencePaths.contains { $0.hasSuffix("sample.txt") })
        #expect(!result.evidencePaths.contains { $0.hasSuffix("results.txt") })
        #expect(result.checks.contains { check in
            check.id == "artifact.required_files"
                && check.status == .failed
                && check.summary.contains("results.txt")
        })
        let decision = TaskCompletionPolicy.decide(deliverableVerification: result)
        #expect(decision.shouldBlockCompletion)
        #expect(decision.stopReason == "deliverable_verification_failed")
    }

    @Test("explicit deliverable line does not require command input filenames")
    func explicitDeliverableLineDoesNotRequireCommandInputFilenames() async throws {
        let fixture = try makeFixture(goal: """
        Create this final deliverable:
        - ./results.txt: captured output from running `python3 word_counter.py sample.txt`.
        """)
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let results = (fixture.root as NSString).appendingPathComponent("results.txt")
        try "alpha: 2\nbeta: 1".write(toFile: results, atomically: true, encoding: .utf8)
        fixture.run.appendFileChange(StoredFileChange(
            path: results,
            changeType: StoredFileChangeKind.write.rawValue,
            content: try String(contentsOfFile: results, encoding: .utf8),
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: .init(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(result.canComplete)
        #expect(result.status != "failed")
        #expect(result.checks.contains { check in
            check.id == "artifact.required_files"
                && check.status == .passed
                && !check.summary.contains("word_counter.py")
                && !check.summary.contains("sample.txt")
        })
    }

    @Test("prose output line does not require input filenames")
    func proseOutputLineDoesNotRequireInputFilenames() async throws {
        let fixture = try makeFixture(goal: "Create summary.md from data.csv.")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let summary = (fixture.root as NSString).appendingPathComponent("summary.md")
        try "# Summary\n\nDone.".write(toFile: summary, atomically: true, encoding: .utf8)
        fixture.run.appendFileChange(StoredFileChange(
            path: summary,
            changeType: StoredFileChangeKind.write.rawValue,
            content: try String(contentsOfFile: summary, encoding: .utf8),
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: .init(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(result.canComplete)
        #expect(result.status != "failed")
        #expect(result.checks.contains { check in
            check.id == "artifact.required_files"
                && check.status == .passed
                && !check.summary.contains("data.csv")
        })
    }

    @Test("input-first prose output line does not require input filenames")
    func inputFirstProseOutputLineDoesNotRequireInputFilenames() async throws {
        let fixture = try makeFixture(goal: "Use data.csv to create summary.md.")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let summary = (fixture.root as NSString).appendingPathComponent("summary.md")
        try "# Summary\n\nDone.".write(toFile: summary, atomically: true, encoding: .utf8)
        fixture.run.appendFileChange(StoredFileChange(
            path: summary,
            changeType: StoredFileChangeKind.write.rawValue,
            content: try String(contentsOfFile: summary, encoding: .utf8),
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: .init(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(result.canComplete)
        #expect(result.status != "failed")
        #expect(result.checks.contains { check in
            check.id == "artifact.required_files"
                && check.status == .passed
                && !check.summary.contains("data.csv")
        })
    }

    @Test("deliverable event payload round trips through typed decoder")
    func deliverableEventPayloadRoundTripsThroughTypedDecoder() throws {
        let runID = UUID()
        let result = TaskDeliverableVerificationResult(
            version: 1,
            profile: .standaloneWebArtifact,
            level: .syntaxVerified,
            status: "passed",
            canComplete: true,
            requiresHumanReview: false,
            summary: "Verified index.html.",
            checks: [
                TaskDeliverableCheck(
                    id: "javascript.syntax",
                    title: "JavaScript syntax",
                    status: .passed,
                    summary: "Syntax passed.",
                    path: "index.html"
                )
            ],
            evidencePaths: ["index.html"],
            runID: runID,
            verifiedAt: Date(timeIntervalSince1970: 1_700)
        )

        let encoded = TaskDeliverableVerificationService.encode(result)
        switch TaskDeliverableVerificationService.decodeResult(encoded) {
        case .success(let decoded):
            #expect(decoded.profile == .standaloneWebArtifact)
            #expect(decoded.level == .syntaxVerified)
            #expect(decoded.status == "passed")
            #expect(decoded.runID == runID)
            #expect(decoded.verifiedAt == Date(timeIntervalSince1970: 1_700))
            #expect(decoded.checks.first?.id == "javascript.syntax")
        case .failure(let error):
            Issue.record("Expected deliverable payload to decode, got \(error)")
        }
    }

    @Test("Quarto-style page checks only its JavaScript blocks, not its JSON data block")
    func quartoStylePageSkipsJSONDataBlock() async throws {
        let fixture = try makeFixture(goal: "create a web page with html and javascript")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let html = """
        <!DOCTYPE html>
        <html><head>
        <script src="site_libs/quarto-nav/quarto-nav.js"></script>
        <script id="quarto-search-options" type="application/json">{
          "location": "navbar",
          "copy-button": false
        }</script>
        <script type="text/javascript">
        const typesetMath = (el) => { return el; };
        </script>
        </head><body><script>window.document.addEventListener("DOMContentLoaded", () => {});</script></body></html>
        """
        try html.write(
            toFile: (fixture.folder as NSString).appendingPathComponent("about.html"),
            atomically: true,
            encoding: .utf8
        )
        let checked = CheckedSources()

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: nodeLikeEnvironment(recording: checked)
        )

        #expect(result.canComplete)
        #expect(result.level == .syntaxVerified)
        #expect(!TaskCompletionPolicy.decide(deliverableVerification: result).shouldBlockCompletion)
        #expect(checked.sources.count == 2)
        #expect(!checked.sources.contains { $0.contains("\"location\"") })
        let jsonBlock = result.checks.first { $0.id == "javascript.syntax.inline.1" }
        #expect(jsonBlock?.status == .skipped)
        #expect(jsonBlock?.summary.contains("application/json") == true)
        #expect(result.checks.filter { $0.id.hasPrefix("javascript.syntax.inline") && $0.status == .passed }.count == 2)
    }

    @Test("JSON-LD, import map and template blocks are reported as skipped, never failed")
    func dataOnlyScriptBlocksAreSkipped() async throws {
        let fixture = try makeFixture(goal: "create a web page with html and javascript")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let html = """
        <!doctype html>
        <html><head>
        <script type="application/ld+json">{"@context": "https://schema.org", "@type": "Article"}</script>
        <script type=importmap>{"imports": {"app": "./app.js"}}</script>
        <script type="text/x-template" id="row"><tr><td>{{ name }}</td></tr></script>
        </head><body></body></html>
        """
        try html.write(
            toFile: (fixture.folder as NSString).appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )
        let checked = CheckedSources()

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: nodeLikeEnvironment(recording: checked)
        )

        #expect(result.canComplete)
        #expect(result.status == "review_needed")
        #expect(!result.checks.contains { $0.status == .failed })
        #expect(checked.sources.isEmpty)
        #expect(result.checks.filter { $0.id.hasPrefix("javascript.syntax.inline") && $0.status == .skipped }.count == 3)
    }

    @Test("type=module blocks are still syntax-checked as JavaScript")
    func moduleScriptBlocksAreSyntaxChecked() async throws {
        let fixture = try makeFixture(goal: "create a web page with html and javascript")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let html = """
        <!doctype html>
        <html><body><script type="module">import { start } from "./app.js"; start(</script></body></html>
        """
        try html.write(
            toFile: (fixture.folder as NSString).appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )
        let checked = CheckedSources()

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(checkJavaScriptSyntax: { source, _, _ in
                checked.append(source)
                return .failed("SyntaxError: missing ) after argument list")
            })
        )

        #expect(checked.sources.count == 1)
        #expect(!result.canComplete)
        #expect(TaskCompletionPolicy.decide(deliverableVerification: result).stopReason == "deliverable_verification_failed")
    }

    @Test("Each script reaches the checker with the kind its container declares")
    func scriptKindReachesTheChecker() async throws {
        let fixture = try makeFixture(goal: "create a web page with html and javascript")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let files = [
            "index.html": "<!doctype html><html><body><script>start()</script><script type=\"module\">boot()</script></body></html>",
            "app.mjs": "export const ready = true;",
            "util.js": "const helper = 1;"
        ]
        for (name, text) in files {
            try text.write(
                toFile: (fixture.folder as NSString).appendingPathComponent(name),
                atomically: true,
                encoding: .utf8
            )
        }
        let checked = CheckedSources()

        _ = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: TaskDeliverableVerificationEnvironment(checkJavaScriptSyntax: { _, label, kind in
                checked.append("\(label)=\(kind)")
                return .passed
            })
        )

        let seen = checked.sources
        for expected in ["index.html inline script 1=classicScript", "index.html inline script 2=module",
                         "app.mjs=module", "util.js=unknown"] {
            #expect(seen.contains { $0.hasSuffix(expected) }, "missing \(expected) in \(seen)")
        }
    }

    @Test("inline script type attribute decides whether a block is JavaScript")
    func inlineScriptTypeClassification() {
        let cases: [(html: String, isJavaScript: Bool)] = [
            ("<script>a()</script>", true),
            ("<script type=\"\">a()</script>", true),
            ("<script type=module>a()</script>", true),
            ("<script TYPE='Text/JavaScript'>a()</script>", true),
            ("<script type=\" text/javascript \">a()</script>", true),
            ("<script type=\"application/x-javascript\">a()</script>", true),
            ("<script data-type=\"application/json\">a()</script>", true),
            ("<script type=\"text/javascript; charset=utf-8\">{}</script>", false),
            ("<script type=\" module \">{}</script>", false),
            ("<script type=\"  \">{}</script>", false),
            ("<script type=\"application/json\">{}</script>", false),
            ("<script type=\"application/ld+json\">{}</script>", false),
            ("<script type=\"importmap\">{}</script>", false),
            ("<script type=\"text/template\">{}</script>", false),
            ("<script type=\"text/x-handlebars-template\">{}</script>", false)
        ]

        for testCase in cases {
            let scripts = TaskDeliverableVerificationService.inlineScripts(in: testCase.html)
            #expect(scripts.count == 1, "\(testCase.html)")
            #expect(scripts.first?.isJavaScript == testCase.isJavaScript, "\(testCase.html)")
        }
        #expect(TaskDeliverableVerificationService.inlineScripts(in: "<script src=\"a.js\"></script>").isEmpty)
        // A script cut off before its end tag never runs, so it is not checked.
        #expect(TaskDeliverableVerificationService.inlineScripts(in: "<script>a()</script><script>bad(").map(\.body) == ["a()"])
    }

    private func makeFixture(goal: String) throws -> (
        root: String,
        container: ModelContainer,
        folder: String,
        task: AgentTask,
        run: TaskRun
    ) {
        let root = try temporaryRoot()
        let container = try makeDeliverableVerificationContainer()
        let context = ModelContext(container)
        let workspace = Workspace(name: "Deliverable Verification", primaryPath: root)
        let task = AgentTask(title: "Deliverable Verification", goal: goal, workspace: workspace)
        let run = TaskRun(task: task)
        run.startedAt = Date().addingTimeInterval(-30)
        run.completedAt = Date()
        run.status = .completed
        run.stopReason = "completed"
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        return (root, container, folder, task, run)
    }

    private func temporaryRoot() throws -> String {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-deliverable-verification-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}

/// Records what reaches the syntax checker and, like node, rejects a bare
/// JSON object literal.
private final class CheckedSources: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var sources: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func append(_ source: String) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(source)
    }
}

private func nodeLikeEnvironment(recording checked: CheckedSources) -> TaskDeliverableVerificationEnvironment {
    TaskDeliverableVerificationEnvironment(checkJavaScriptSyntax: { source, _, _ in
        checked.append(source)
        return source.hasPrefix("{") ? .failed("SyntaxError: Unexpected token ':'") : .passed
    })
}
