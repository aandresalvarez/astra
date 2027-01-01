import Foundation
import Observation
import ASTRACore

/// What the page of a new capability asks: closures, so that a test answers for
/// a server, for this Mac and for an agent.
struct CapabilityNewTools: Sendable {
    /// Writes a first text for what tasks should know.
    typealias Writer = @Sendable (CapabilityForm) async throws -> String

    var checkServer: @Sendable (String) async -> MCPServerCheckResult = { _ in .failed("") }
    /// Where a program is. Nil when this Mac does not have it.
    var findProgram: @Sendable (String) async -> String? = { _ in nil }
    /// Nil when no agent is set up, so nobody could write it.
    var findWriter: @Sendable () async -> Writer? = { nil }
    /// Someone who types a name has not finished it yet.
    var pause: @Sendable () async -> Void = {}
}

/// The page of a new capability, or of the change of one, as the person left
/// it. The window keeps it: what is typed here stays when they look at another
/// page.
///
/// Three answers come late: of a server, of this Mac, and of an agent that
/// writes. Each of them counts only for the text it was asked about.
@MainActor
@Observable
final class CapabilityNewModel {
    enum ServerCheck: Equatable {
        case none
        case running
        case works(MCPServerFinding)
        /// It wants a key or a sign-in before it says what it can do. With the
        /// last words of a program that stopped without its key.
        case asksForSignIn(lastWords: String?)
        case failed(String)
    }

    enum Program: Equatable {
        /// Nothing is typed, or the answer is not there yet.
        case unknown
        case found(String)
        case missing
    }

    private(set) var form: CapabilityForm
    private(set) var serverCheck = ServerCheck.none
    private(set) var program = Program.unknown
    private(set) var isWriting = false
    /// Why there is no first text.
    private(set) var writingError: String?
    /// The first text that came last. The field takes it as one step of typing,
    /// so Undo takes it away.
    private(set) var firstDraft: String?
    private(set) var isSaving = false
    /// Whether somebody can write a first text.
    private(set) var hasWriter = false
    /// Why this text cannot be saved over the capability as it is now.
    private(set) var conflict: CapabilityNewConflict?

    @ObservationIgnored private let tools: CapabilityNewTools
    /// The page as it was before the person changed something.
    @ObservationIgnored private var original: CapabilityForm
    @ObservationIgnored private var writer: CapabilityNewTools.Writer?
    @ObservationIgnored private var checking: Task<Void, Never>?
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?

    init(_ form: CapabilityForm, tools: CapabilityNewTools = CapabilityNewTools()) {
        self.form = form
        self.tools = tools
        original = form
    }

    deinit {
        checking?.cancel()
        looking?.cancel()
        writing?.cancel()
    }

    // MARK: What is typed

    /// The only way the form changes. What follows from a change is here, so no
    /// field can forget it.
    func change(_ edit: (inout CapabilityForm) -> Void) {
        let before = form
        var after = form
        edit(&after)
        guard after != before else { return }
        form = after
        if after.instructions != before.instructions {
            stopWriting()
            writingError = nil
        }
        stopWriting(unless: after.givesTheSameDraft(as: before))
        if after.server != before.server {
            stopChecking()
            serverCheck = .none
            form.checkedServer = nil
        }
        // A server that is not asked for any more does not go on running.
        if after.need != .server { stopChecking() }
        if after.program != before.program { lookForProgram() }
    }

    var isEditing: Bool { form.editing != nil }

    /// Whether the person changed something of a capability.
    var isChanged: Bool { isEditing && form != original }

    /// Whether it holds something that only the person has. What a new one needs
    /// is a choice, and no work yet.
    var isUnsaved: Bool {
        conflict != nil || [\CapabilityForm.name, \.line, \.instructions, \.program, \.server].contains {
            form[keyPath: $0] != original[keyPath: $0]
        }
    }

    /// A change that changes nothing is not saved: it would give the capability
    /// a new version.
    var canSave: Bool { form.canSave && !isSaving && (!isEditing || isChanged) }

    /// The one that is installed is another one now, for example after a change
    /// in another window. What the person did not touch follows it. Nil when it
    /// is not here any more.
    ///
    /// A field that changed on both sides has no right text, so then the form
    /// stays on the old one. The save knows by that, and refuses it.
    func follow(_ package: PluginPackage?) {
        guard isEditing, !isSaving else { return }
        guard let package else {
            if isChanged { conflict = .removed }
            return
        }
        guard form.editing != package else {
            conflict = nil
            return
        }
        let fresh = CapabilityForm(editing: package)
        var now = fresh
        for field in [\CapabilityForm.name, \.line, \.instructions] {
            let mine = form[keyPath: field], before = original[keyPath: field], theirs = fresh[keyPath: field]
            guard mine != before, mine.trimmed != theirs.trimmed else { continue }
            guard theirs == before else {
                conflict = .changed
                return
            }
            now[keyPath: field] = mine
        }
        conflict = nil
        original = fresh
        stopWriting(unless: now.givesTheSameDraft(as: form))
        form = now
    }

    // MARK: The server

    /// Starts it or calls it, once. Only after a click or Return: a command runs
    /// a program on this Mac.
    func checkServer() {
        let input = form.server
        guard !input.isBlank else { return }
        stopChecking()
        serverCheck = .running
        checking = Task { [weak self, tools] in
            let result = await tools.checkServer(input)
            guard !Task.isCancelled else { return }
            self?.take(result, for: input)
        }
    }

    /// Also when the person leaves the page: nothing goes on running that they
    /// cannot see.
    func stopChecking() {
        checking?.cancel()
        checking = nil
        if serverCheck == .running { serverCheck = .none }
    }

    private func take(_ result: MCPServerCheckResult, for input: String) {
        guard serverCheck == .running, form.server == input else { return }
        checking = nil
        form.take(result, for: input)
        serverCheck = switch result {
        case .works(let finding): .works(finding)
        case .needsSignIn(_, let lastWords): .asksForSignIn(lastWords: lastWords)
        case .failed(let reason): .failed(reason)
        }
    }

    // MARK: The program

    private func lookForProgram() {
        looking?.cancel()
        looking = nil
        program = .unknown
        let name = form.program.trimmed
        guard !name.isEmpty else { return }
        looking = Task { [weak self, tools] in
            await tools.pause()
            guard !Task.isCancelled else { return }
            let path = await tools.findProgram(name)
            guard !Task.isCancelled, let self, form.program.trimmed == name else { return }
            program = path.map(Program.found) ?? .missing
        }
    }

    // MARK: A first text

    /// Only while there is something to write it from, and nothing to lose.
    var offersDraft: Bool { hasWriter && !isWriting && !form.line.isBlank && form.instructions.isBlank }

    func findWriter() async {
        guard writer == nil, let found = await tools.findWriter() else { return }
        writer = found
        hasWriter = true
    }

    func writeDraft() {
        guard offersDraft, let writer else { return }
        isWriting = true
        writingError = nil
        let form = form
        writing = Task { [weak self] in
            let result: Result<String, Error>
            do { result = .success(try await writer(form)) } catch { result = .failure(error) }
            guard !Task.isCancelled else { return }
            self?.takeDraft(result)
        }
    }

    func stopWriting() {
        writing?.cancel()
        writing = nil
        isWriting = false
    }

    /// A text about the old name or program must not land in the new form.
    private func stopWriting(unless isSame: Bool) {
        if isWriting, !isSame { stopWriting() }
    }

    private func takeDraft(_ result: Result<String, Error>) {
        guard isWriting else { return }
        stopWriting()
        switch result {
        case .success(let text):
            guard form.instructions.isBlank, !text.isBlank else { return }
            firstDraft = text
            form.instructions = text
        case .failure(let error):
            writingError = error.localizedDescription
        }
    }

    // MARK: Saving

    /// Saves once, also after a second click. `save` says why it failed on the
    /// page, and gives the ID of the capability when it worked.
    func save(with save: @escaping @MainActor (CapabilityForm) async -> String?, then saved: @escaping @MainActor (String) -> Void) {
        guard canSave else { return }
        isSaving = true
        stopWriting()
        let form = form
        // Not a task of the page: it finishes also when the person goes on.
        Task {
            let id = await save(form)
            isSaving = false
            if let id { saved(id) }
        }
    }

    /// Nobody needs an answer any more.
    func stop() {
        stopChecking()
        stopWriting()
        looking?.cancel()
        looking = nil
    }
}

extension CapabilityForm {
    /// The page of its first connection comes after it.
    var connectsAnAccount: Bool { editing == nil && need == .account }

    /// Whether an agent is asked the same for a first text (`CapabilityFirstDraft`).
    func givesTheSameDraft(as other: CapabilityForm) -> Bool {
        name == other.name && line == other.line && need == other.need && program == other.program
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var isBlank: Bool { trimmed.isEmpty }
}
