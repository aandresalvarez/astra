import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A request and the files it owes; typed, so the table compiles quickly.
struct DescribedFiles: Sendable {
    let goal: String
    let filenames: Set<String>

    init(_ goal: String, _ filenames: Set<String>) {
        self.goal = goal
        self.filenames = filenames
    }
}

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

    @Test("Words to type into a field are not a deliverable", arguments: [
        "Read the page I gave you. Then write \"South is missing files\" in the Note field and press Save note.",
        "Write “the script is late” into the comment box.",
        "Type 'report.csv' in the search bar and open the first result.",
        "Enter \"new dashboard\" in the field.",
        "Write \"The website of every partner was checked before the March delivery\" in the Note field."
    ])
    func typedWordsAreNotDeliverables(goal: String) {
        // The titles a task starts with are the goal, cut with and without dots.
        for title in [goal.count > 60 ? String(goal.prefix(57)) + "..." : goal, String(goal.prefix(60))] {
            #expect(!TaskDeliverableExpectation.requiresDeliverableArtifact(AgentTask(title: title, goal: goal)))
        }
    }

    @Test("A file asked for beside words to type stays owed", arguments: [
        "Write \"Hello\" in the title field of a new HTML file.",
        "Write \"done\" in the Note field and create a CSV file.",
        "Write \"South\" in a file.",
        "Write a script that types \"South\" in the Note field.",
        "Create a \"Delivery\" dashboard."
    ])
    func filesBesideTypedWordsStayOwed(goal: String) {
        #expect(TaskDeliverableExpectation.requiresDeliverableArtifact(AgentTask(title: "Task", goal: goal)))
    }

    @Test("Only the quoted words go, and only when they go into a field", arguments: [
        ("Write \"a file\" in the Note field and save it.", "Write \"\" in the Note field and save it."),
        ("Put \"notes.txt\" in the field folder.", "Put \"notes.txt\" in the field folder."),
        ("Put \"notes.txt\" in the input folder.", "Put \"notes.txt\" in the input folder."),
        ("Write \"notes.txt\" and fill the field.", "Write \"notes.txt\" and fill the field."),
        ("Write \"config.json\" in the repo and add a field.", "Write \"config.json\" in the repo and add a field."),
        ("Write \"notes.txt\" in the folder of the field.", "Write \"notes.txt\" in the folder of the field."),
        ("Save \"notes.txt\" in the Note field.", "Save \"notes.txt\" in the Note field.")
    ])
    func typedWordsGoAlone(text: String, kept: String) {
        #expect(DeliverableTypedText.removing(from: text) == kept)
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

    @Test("Asking to see a command's output does not make its files deliverables", arguments: [
        "Run these two commands exactly. Show me the output, or the exact error. Command one: gh pr list - Command two: mkdir -p /tmp/d && cd /tmp/d && echo '{name: t}' > dbt_project.yml && echo '{t: {target: dev}}' > profiles.yml && uvx --from dbt-bigquery dbt show --inline 'select 1' --profiles-dir .",
        "Show me the output of: cat settings.yml",
        "Show me the output of:\necho '{}' > /tmp/check/profiles.yml && dbt debug --profiles-dir /tmp/check",
        "Please show me the full output of `python3 check.py`.",
        "Run `echo x > /tmp/settings.yml` and show me the output",
        "Run `echo x > /tmp/settings.yml` and show me the output.",
        "Show me the exact command output of: docker exec app cat settings.yml"
    ])
    func seeingAnOutputIsNotADeliverable(goal: String) {
        let task = AgentTask(title: String(goal.prefix(60)), goal: goal)
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(task).isEmpty)
        #expect(!TaskDeliverableExpectation.requiresDeliverableArtifact(task))
    }

    @Test("A file the request asks for stays owed beside a request to see an output", arguments: [
        "Create report.md. Then show me the output of: cat report.md",
        "Show me the output of: bash gen > report.md. Then save report.md in the project.",
        "Show me the output of: bash gen > report.md. Required deliverable: report.md.",
        "Show me the output of: echo x > /tmp/report.md\nRequired deliverables:\n- /tmp/report.md",
        "Required deliverables:\n- /tmp/report.md\nShow me the output of: printf x > /tmp/report.md",
        "Required output file: printf x > /tmp/report.md",
        "Output file: /tmp/report.md\nShow me the output of: echo x > /tmp/report.md",
        "Show me the outputs:\n- report.md",
        "Show me the output file report.md",
        "Show me the output (as report.md)",
        "Show me the output **file** report.md",
        "Show me the output as report.md",
        "Outputs: report.md"
    ])
    func filesTheRequestAsksForStayOwed(goal: String) {
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(AgentTask(title: "Task", goal: goal)) == ["report.md"])
    }

    @Test("What a command reads is not a deliverable, however the command is introduced", arguments: [
        "Run python build.py and tell me what happened",
        "Run script.py and give me the output",
        "Run ./gen.sh data.csv and give me the output",
        "Run dbt run --select x.sql --vars vars.yml and report the output",
        "Run node build.js and paste the output",
        "Run cat /a.txt, then grep foo /b.csv, and give me the output",
        "Run `awk '{print $1}' data.csv | sort | uniq -c` and paste the output",
        "Run grep \"save and output\" notes.txt and paste the output",
        "Run 'cat /lock.txt' and paste the output",
        "Run `cat lock.txt",
        "Execute docker exec app cat settings.yml. Tell me the output.",
        "Command output of: mytool --in data.csv",
        "Show me its output: DBT_X=1 dbt show --profiles profiles.yml",
        "Run these commands and list the outputs:\n- cat /a.txt\n- head -3 /b.csv\n- python make.py",
        "Run this:\n\n```\ndbt build --select models.yml\n```",
        "Output the contents of /etc/app/config.json here",
        "Run this and paste the output:\n```bash\npython build.py --config settings.json --verbose\ncat a.txt\n```",
        "Run the commands below and paste the output.\n\npython build.py",
        "Run the script build.py and paste the output",
        "Run python -u build.py data.csv and paste the output",
        "What does cat /lock.txt output?",
        "Read from /srv/lock.txt and output its first line",
        "Run “cat /a.txt” and paste the output",
        "Ejecuta `cat /lock.txt` y pega el output",
        "Ejecuta este comando y muestrame el output: cat /version /lock.txt; pwd"
    ])
    func commandInputsAreNotDeliverables(goal: String) {
        let task = AgentTask(title: String(goal.prefix(60)), goal: goal)
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(task).isEmpty)
        #expect(!TaskDeliverableExpectation.requiresDeliverableArtifact(task))
    }

    @Test("A file asked for beside a command stays owed, and only that file", arguments: [
        "save it as report.md",
        "Run python gen.py to create report.md",
        "Run python gen.py so that it will generate report.md",
        "Run python gen.py; then save the output in report.md",
        "Run python gen.py (it must create report.md)",
        "Run python gen.py save as report.md",
        "Run cat a.txt; make sure to create report.md",
        "Run cat a.txt|sort and create report.md",
        "Run `python gen.py > report.md` and paste the output",
        "Run python gen.py data.csv -o report.md and paste the output",
        "Save the output of python gen.py as report.md",
        "Create the file with `touch report.md`",
        "Create report.md, then run cat report.md and show me the output.",
        "Create report.md from /srv/a.csv and /srv/b.csv",
        "Create report.md from /srv/a.csv and b.csv",
        "Write a summary using /srv/out/report.md as the filename",
        "After running cat a.txt create report.md",
        "After running ./setup.sh create report.md",
        "Run python gen.py\nOutput: report.md",
        "Run these commands:\n- cat a.txt\n\nDeliverables:\n- report.md",
        "Outputs:\n- report.md: from `cat a.txt`",
        "```bash\ncat a.txt\n\nCreate report.md",
        "Save the output of git log --oneline, report.md",
        "Write a file with the output of ls -la called report.md",
        "Write the contents of ~/notes/report.md",
        "Create the file my cron job reads /srv/report.md",
        "Create the file the server reads /srv/report.md",
        "Create a file that the app will read from /srv/report.md",
        "Create a script that reads /srv/a.csv and writes report.md",
        "Write the summary using /srv/out/report.md as the output path",
        "Write the summary using /srv/out/report.md as output path",
        "Run python gen.py --output 'output files/report.md' and paste its output",
        "Run `python gen.py | tee 'output files/report.md'` and paste its output"
    ])
    func filesAskedForBesideACommandStayOwed(goal: String) {
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(AgentTask(title: "Task", goal: goal)) == ["report.md"])
    }

    nonisolated static let describedFiles: [DescribedFiles] = [
        DescribedFiles("Create and run analysis.py", ["analysis.py"]),
        DescribedFiles("Create and run `python analysis.py`", ["analysis.py"]),
        DescribedFiles("Write a program that I can run with `python hello.py`", ["hello.py"]),
        DescribedFiles("Create and run `go run main.go`", ["main.go"]),
        DescribedFiles("Create and run `java Main.java`", ["main.java"]),
        DescribedFiles("Create and run uv run analysis.py", ["analysis.py"]),
        DescribedFiles("Create and run python 'analysis.py'", ["analysis.py"]),
        DescribedFiles("Create and run python -W error -u analysis.py", ["analysis.py"]),
        DescribedFiles("Create and run rustc main.rs -o main && ./main", ["main.rs"]),
        DescribedFiles("Run `printf x | tee a.txt b.txt` and paste the output", ["a.txt", "b.txt"]),
        DescribedFiles("Write two reports using /srv/a.md and /srv/b.md as output paths", ["a.md", "b.md"]),
        DescribedFiles("Save the following outputs:\n- `head count.csv`", ["count.csv"]),
        DescribedFiles("Build a web page that loads /js/app.js and /css/styles.css", ["app.js", "styles.css"]),
        DescribedFiles("Create a test suite so `pytest test_app.py` passes", ["test_app.py"]),
        DescribedFiles("Output: python script analysis.py", ["analysis.py"]),
        DescribedFiles("I need a command line tool, output: main.go", ["main.go"]),
        DescribedFiles("Run the generator and output these files:\n- client.py\n- server.py", ["client.py", "server.py"]),
        DescribedFiles("Run the experiment and give me these outputs:\n- test metrics.csv\n- time series.csv", ["metrics.csv", "series.csv"]),
        DescribedFiles("Run these steps:\n- make results.csv\n- make report.md", ["report.md", "results.csv"]),
        DescribedFiles("Save the output as `head count.csv`", ["count.csv"]),
        DescribedFiles("Create `test results.csv`", ["results.csv"]),
        DescribedFiles("Create a new `head count.csv`", ["count.csv"]),
        DescribedFiles("Required output filename: `head count.csv`", ["count.csv"])
    ]

    @Test("Words that only look like a command keep their files", arguments: describedFiles)
    func describedFilesStayOwed(request: DescribedFiles) {
        let task = AgentTask(title: "Task", goal: request.goal)
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(task) == request.filenames)
    }

    @Test("A command in one acceptance criterion does not swallow the next")
    func commandsStopAtTheirAcceptanceCriterion() {
        let task = AgentTask(title: "Task", goal: "Prepare the analysis")
        task.acceptanceCriteria = ["Run ./check.sh", "Create report.md"]
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(task) == ["report.md"])
        task.acceptanceCriteria = ["Run ./check.sh", "Create a website"]
        #expect(TaskDeliverableExpectation.requiresStandaloneArtifact(task))
    }

    @Test("A page asked for after a command is still owed", arguments: [
        "Run `node build.js` and create an HTML page",
        "Run npm run build and create a website",
        "Run ls -la, write csv file",
        "Run this task: make a website",
        "Write a script to run cat on every file"
    ])
    func artifactAskedForAfterACommandStaysOwed(goal: String) {
        #expect(TaskDeliverableExpectation.requiresStandaloneArtifact(AgentTask(title: "Task", goal: goal)))
    }

    @Test("Asking to see an output does not change the rest of the request")
    func seeingAnOutputLeavesTheRequestAlone() {
        let page = "Show me the output of: cd /tmp && echo x | tee report.md, then create an HTML page"
        #expect(TaskDeliverableExpectation.requiresStandaloneArtifact(AgentTask(title: "Task", goal: page)))
        let named = "Required deliverable: output.csv. Show me the output.csv."
        #expect(TaskDeliverableExpectation.requiredOutputFilenames(AgentTask(title: "Task", goal: named)) == ["output.csv"])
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
