import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Text-only deliverable intent")
@MainActor
struct TaskTextOnlyDeliverableTests {
    nonisolated static let textRequests = [
        "ASTRA_TEXT_ONLY_REPRO. Write five numbered sentences about testing a desktop app. Answer only in this chat.",
        "Write five numbered sentences about testing a desktop app.",
        "Write about a desktop app.",
        "Write what the app does.",
        "Put the app in the foreground.",
        "Write exactly 60 numbered lines. Each line should contain a different short sentence about testing a desktop app with a large synthetic chat history.",
        "Write a summary of the app's UI.",
        "Write an explanation of how to build a website.",
        "Explain how to build a website.",
        "Write an explanation: how to build a website.",
        "How do I create an app?",
        "Write a tutorial on how to create a website.",
        "Review the app and write five sentences about its UI.",
        "Create a document describing a dashboard.",
        "Generate a checklist for reviewing an HTML file.",
        "Write a report about generating a CSV file.",
        "Write a paragraph about an HTML file.",
        "Write a paragraph about the contents of a CSS file.",
        "Write a report about a CSV file.",
        "Explain how to save a paragraph into an HTML file.",
        "Do not write a paragraph about testing into an HTML file.",
        "Write a summary about an app and do not create a file.",
        "Do not create a file and build an app.",
        "Do not create a file; write five sentences about an app."
    ]

    @Test("An answer's subject does not become a file requirement", arguments: textRequests)
    func textRequestsDoNotRequireArtifacts(goal: String) {
        let task = AgentTask(title: "Text response", goal: goal)
        #expect(!TaskDeliverableExpectation.requiresDeliverableArtifact(task))
    }

    @Test("Creation requests retain their deliverable requirement", arguments: [
        "Build a local app so the team can install it.",
        "Generate a what-if dashboard.",
        "Create an about web page.",
        "Write a how-to app.",
        "Put this in files.",
        "Create a UI for browsing tickets.",
        "Createan app for the team.",
        "Create:\n- a desktop app",
        "Create the following:\n- a UI for tickets",
        "Write a script explaining how an app works.",
        "Write a paragraph into a text file about the app.",
        "Write a paragraph about the app into a text file.",
        "Write a summary about the app as a file.",
        "Write five sentences about an app and create a website.",
        "Explain how apps work and create a CSV file.",
        "Write a short summary and build a local app.",
        "Write a paragraph not longer than five lines and create a website.",
        "Write a summary about an app, then save it as a file.",
        "Write a summary about an app. Save it as notes.txt."
    ])
    func creationRequestsStillRequireArtifacts(goal: String) {
        #expect(TaskDeliverableExpectation.requiresDeliverableArtifact(AgentTask(title: "Task", goal: goal)))
    }

    @Test("Creation headers govern labeled and numbered list items", arguments: [
        "Create the following artifacts:\n- a website",
        "Create:\n1. a website",
        "Create the following outputs:\n1) a website",
        "Generate these deliverables:\n+ a script",
        "Build the following items:\n• a dashboard",
        "Create artifacts:\n1. a short summary about scheduling\n2. a website",
        "Write the following files:\n1. a short summary about an app",
        "Create:\n1. five sentences about an app\n2. a website",
        "Create the following artifacts: 12. a website",
        "Create:\r\n1. a website",
        "Create:\n  1) a website",
        "Do not create the following:\n1. a website\n\nCreate:\n1. a dashboard"
    ])
    func creationListsRequireArtifacts(goal: String) {
        #expect(TaskDeliverableExpectation.requiresStandaloneArtifact(AgentTask(title: "Task", goal: goal)))
    }

    @Test("A file a command only writes to a scratch folder is not a deliverable", arguments: [
        "Run these two commands exactly. Show me the output, or the exact error. Command one: gh pr list - Command two: mkdir -p /tmp/d && cd /tmp/d && echo '{name: t}' > dbt_project.yml && echo '{t: {target: dev}}' > profiles.yml && uvx --from dbt-bigquery dbt show --inline 'select 1' --profiles-dir .",
        "Show me the output of:\necho '{}' > /tmp/check/profiles.yml && dbt debug --profiles-dir /tmp/check",
        "Show me the output of: cd \"/tmp\" && mkdir d && cd d && echo x | tee -a settings.yml && cat settings.yml",
        "Show me the output of: mkdir -p ~/.dbt && echo '{}' > ~/.dbt/profiles.yml && dbt debug",
        "Show me the output of: cd $TMPDIR && echo '{}' >> profiles.yml && dbt debug",
        "Show me the output of: rm -f /tmp/profiles.yml && echo '{}' > /tmp/profiles.yml && dbt debug",
        "Don't stop on errors. Show me the output of: cd /tmp && echo \"$(date)\" > settings.yml && (cat settings.yml)",
        "Show me the output of: docker exec app sh -c 'cd /tmp && echo x > settings.yml && make >> settings.yml'",
        "Show me the output of: cd /tmp && cd check && echo x > settings.yml && cat settings.yml",
        "Show me the output of: cd /tmp && echo x > \"settings.yml\" && cat 'settings.yml'",
        "Show me the output of: cd /tmp && make > preview.html && cat preview.html",
        "Show me the output of: cd /tmp && (true; echo x | tee settings.yml) 2>&1 && ls . && cat settings.yml"
    ])
    func scratchFilesOfACommandAreNotOwed(goal: String) {
        let task = AgentTask(title: String(goal.prefix(60)), goal: goal)
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(task).isEmpty)
        #expect(!TaskDeliverableExpectation.requiresDeliverableArtifact(task))
    }

    @Test("A file the request asks for stays owed when a command names it too", arguments: [
        // Written in the workspace.
        "Show me the output of: bash gen > report.md",
        "Show me the output of: cd reports && bash gen > report.md",
        "Show me the output of: cd ~/Documents/project && bash gen > report.md",
        "Show me the output of: cd /tmp/../work && bash gen > report.md",
        // Written before the command leaves the workspace.
        "Show me the output of: bash gen > report.md && cd /tmp && ls",
        // Written after a `cd` that no longer counts.
        "Show me the output of: (cd /tmp && pwd) && bash gen > report.md",
        "Show me the output of: sh -c 'cd /tmp && ls' && bash gen > report.md",
        "Show me the output of: cd /tmp && ls && cd - && bash gen > report.md",
        "Show me the output of: cd /tmp && ls && cd && bash gen > report.md",
        "Show me the output of: cd /tmp && pushd /work && bash gen > report.md",
        // Written where the `cd` may not have happened.
        "Show me the output of: printf '%s' cd /tmp > report.md",
        "Show me the output of: echo Step: cd /tmp && bash gen > report.md",
        "Show me the output of: cd /tmp/missing || bash gen > report.md",
        "Show me the output of: cd /tmp/missing && ls || bash gen > report.md",
        "Show me the output of: cd /tmp | cat && bash gen > report.md",
        "Show me the output of: cd /tmp & wait; bash gen > report.md",
        "Show me the output of: cd /tmp/missing; bash gen > report.md",
        "Show me the output of: cd /tmp && (cd /work; bash gen > report.md)",
        "Show me the output of: cd /tmp && (cd /work || exit; bash gen > report.md)",
        // Written by a container, whose folders are its own.
        "Show me the output of: cd /tmp && docker exec --workdir /app runner sh -c 'echo x > report.md'",
        "Show me the output of: cd /tmp && bash -c 'docker exec runner sh -c \"echo x > report.md\"'",
        "Show me the output of: cd /tmp && echo x > report.md && docker exec -i runner tee report.md",
        // Asked for after the command.
        "Show me the output of: cd /tmp && bash gen > report.md. Required deliverable: report.md.",
        "Show me the output of: cd /tmp && bash gen > report.md. The project needs **report.md**.",
        "Show me the output of: echo x > /tmp/report.md\nRequired deliverable: /tmp/report.md",
        "Required deliverable: /tmp/report.md.\nShow me the output of: echo x > /tmp/report.md",
        "Output file: /tmp/report.md\nShow me the output of: echo x > /tmp/report.md",
        // Written in both places.
        "Show me the output of: echo a > /tmp/report.md && echo b > /work/report.md",
        "Show me the output of: echo a > /tmp/report.md && echo b > report.md",
        "Show me the output of: echo a | tee /tmp/report.md report.md",
        "Show me the output of: echo a > /tmp/report.md && cp /tmp/report.md ./report.md && echo b > /tmp/report.md",
        "Show me the output of: cd /tmp && echo a > report.md && pandoc report.md --output=/work/report.md",
        // Asked for in the request's own words.
        "Create report.md. You can start with: cd /tmp && bash gen > report.md",
        "Show me the output of: cd /tmp && bash gen > report.md. Then save report.md in the project.",
        "Show me the output of: cd /tmp && bash gen > report.md && cp report.md /work",
        "Create report.md\nShow me the output of: cd /tmp && bash gen > report.md"
    ])
    func filesTheRequestAsksForStayOwed(goal: String) {
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(AgentTask(title: "Task", goal: goal)) == ["report.md"])
    }

    @Test("A scratch file does not keep a file with a longer name, or the other way round")
    func scratchFileWithALongerNeighbor() {
        let goal = "Show me the output of: echo a > /tmp/report.md && echo b > final-report.md"
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(AgentTask(title: "Task", goal: goal)) == ["final-report.md"])
        let page = "Create final-preview.html. First show me: echo a > /tmp/preview.html && cat /tmp/preview.html"
        #expect(TaskDeliverableExpectation.requiresStandaloneArtifact(AgentTask(title: "Task", goal: page)))
    }

    @Test("Leaving out a scratch file does not change the rest of the request")
    func scratchFileLeavesTheRequestAlone() {
        for goal in [
            "Show me the output of: cd /tmp && echo x | tee report.md, then create an HTML page",
            "Show me the output of: cd /tmp && echo x | tee report.md then create an HTML page"
        ] {
            #expect(TaskDeliverableExpectation.requiresStandaloneArtifact(AgentTask(title: "Task", goal: goal)), "\(goal)")
        }
        let named = "Show me the output of: cd /tmp && echo x | tee report.md, then create index.html"
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(AgentTask(title: "Task", goal: named)) == ["index.html"])
        // A temporary script the request also deletes.
        let probe = "Inspect source.csv.\nCreate a temporary script by running echo x > /tmp/probe.py, then delete it."
        #expect(!TaskDeliverableExpectation.requiresDeliverableArtifact(AgentTask(title: "Task", goal: probe)))
    }

    @Test("List normalization preserves negation, text objects, and instruction boundaries", arguments: [
        "Do not create the following artifacts:\n1. a website",
        "Never generate these outputs:\n- a script",
        "Do not write the following files:\n1. a short summary about an app",
        "Write the following:\n1. five sentences about an app\n2. a summary of a website",
        "Explain the following:\n1. how to build a website",
        "Explain how to create the following artifacts:\n1. a website",
        "Write an explanation:\n1. how to build a website",
        "Write the following:\n1. a summary about testing\n\nA website is the topic.",
        "Write the following:\n1. a summary about testing\nA website is the topic."
    ])
    func listsDoNotInventArtifacts(goal: String) {
        #expect(!TaskDeliverableExpectation.requiresDeliverableArtifact(AgentTask(title: "Task", goal: goal)))
    }

    @Test("Explicit file destinations retain their format after a text topic", arguments: [
        "Write a paragraph about testing into an HTML file.",
        "Write a short summary about the app as a CSS file.",
        "Write a report about testing into a CSV file.",
        "Write a paragraph about testing into a JSON file.",
        "Write a paragraph about testing as an XML file.",
        "Write a paragraph about testing in a PDF file.",
        "Write a paragraph about testing into a Parquet file.",
        "Write a paragraph about testing as a .txt file.",
        "Write a paragraph about testing into CSV files."
    ])
    func qualifiedFileDestinationsRequireArtifacts(goal: String) {
        #expect(TaskDeliverableExpectation.requiresStandaloneArtifact(AgentTask(title: "Task", goal: goal)))
    }

    @Test("Context fields cannot lend an artifact noun to a text request")
    func contextDoesNotChangeTextRequest() {
        let task = AgentTask(title: "Desktop app overview", goal: "Write five numbered sentences.")
        task.inputs = ["Topic: a desktop app with an HTML user interface"]
        #expect(!TaskDeliverableExpectation.requiresDeliverableArtifact(task))
    }

    @Test("Text requests neither rewrite the provider prompt nor block successful completion", arguments: [
        "Write five numbered sentences about testing a desktop app. Answer only in this chat.",
        "Write an explanation of how to build a website.",
        "Write the following:\n1. five sentences about an app\n2. a summary of a website",
        "Write a paragraph about an HTML file."
    ])
    func textRequestCompletesWithoutAFile(goal: String) async throws {
        let fixture = try fixture(goal: goal)
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            withExtendedLifetime(fixture.container) {}
        }
        fixture.run.setOutput("Here is the requested text response.")
        #expect(!AgentPromptBuilder.buildPrompt(for: fixture.task).contains("Artifact first-action requirement:"))
        let verification = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task, run: fixture.run, modelContext: fixture.container.mainContext
        )
        #expect(verification.profile == .notRequired)
        #expect(verification.canComplete)
        #expect(!TaskCompletionPolicy.decideSuccessfulCompletion(task: fixture.task, run: fixture.run).shouldBlockCompletion)
    }

    @Test("Real creation still rewrites the prompt and fails verification when its file is missing", arguments: [
        "Write five sentences about an app and create a website.",
        "Create the following artifacts:\n- a website",
        "Create:\n1. a website",
        "Write the following files:\n1. a short summary about an app",
        "Write a paragraph about testing into an HTML file.",
        "Write a short summary about the app as a CSS file.",
        "Write a report about testing into a CSV file.",
        "Create:\n1. a summary about testing\n2. a website"
    ])
    func missingArtifactIsStillBlocked(goal: String) async throws {
        let fixture = try fixture(goal: goal)
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            withExtendedLifetime(fixture.container) {}
        }
        fixture.run.setOutput("Here are five sentences.")
        #expect(AgentPromptBuilder.buildPrompt(for: fixture.task).contains("Artifact first-action requirement:"))
        let verification = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task, run: fixture.run, modelContext: fixture.container.mainContext
        )
        #expect(!verification.canComplete)
        #expect(TaskCompletionPolicy.decideSuccessfulCompletion(task: fixture.task, run: fixture.run).shouldBlockCompletion)
    }

    /// Foundation never evicts a compiled `.regularExpression` pattern, so a
    /// pattern that changes between calls leaks a few hundred KB per call. The
    /// production word set used to yield a new spelling on almost every call:
    /// 2026-11-06 production footprint reached 30 GB of MALLOC_SMALL.
    @Test("Intent parsing reuses one regular-expression pattern per word set")
    func actionPatternIsStableAcrossSetInstances() {
        let words = Array(StandaloneArtifactRequestPolicy.actionWords)
        var patterns = Set<String>()
        // Equal sets rebuilt in different insertion orders, as each caller's
        // per-call union did. Count distinct spellings, not time or memory.
        for iteration in 0..<64 {
            let offset = iteration % max(1, words.count)
            var rotated = Array(words[offset...] + words[..<offset])
            if iteration.isMultiple(of: 2) { rotated.reverse() }
            var rebuilt = Set<String>(minimumCapacity: iteration)
            for word in rotated { rebuilt.insert(word) }
            patterns.insert(TaskIntentLanguagePolicy.actionPattern(for: rebuilt))
        }
        #expect(patterns.count == 1)
    }

    @Test("A longer action form still wins over its prefix in the stable pattern")
    func stablePatternKeepsLongestFormFirst() {
        let pattern = TaskIntentLanguagePolicy.actionPattern(for: ["creat", "create"])
        let forms = pattern.dropFirst("\\b(?:".count).dropLast(")\\b".count).split(separator: "|").map(String.init)
        #expect(forms == forms.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 })
        #expect(TaskIntentLanguagePolicy.affirmativeActionObjects(in: "create a dashboard", words: ["creat", "create"])
            .map(\.verb) == ["create"])
    }

    private func fixture(goal: String) throws -> (root: URL, container: ModelContainer, task: AgentTask, run: TaskRun) {
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-text-intent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = Workspace(name: "Text intent", primaryPath: root.path)
        let task = AgentTask(title: "Task", goal: goal, workspace: workspace)
        let run = TaskRun(task: task)
        container.mainContext.insert(workspace)
        container.mainContext.insert(task)
        container.mainContext.insert(run)
        try container.mainContext.save()
        return (root, container, task, run)
    }
}
