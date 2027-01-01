import SwiftUI

/// What it needs to work. Only the chosen answer asks for more.
struct CapabilityNewNeeds: View {
    /// The fields of an answer start under its name, not under its circle.
    private static let indent: CGFloat = 32

    let model: CapabilityNewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CapabilityPart("What it needs to work") {
            ForEach(CapabilityFormNeed.allCases, id: \.self) { need in
                if need != CapabilityFormNeed.allCases.first { Divider().padding(.leading, Self.indent) }
                VStack(alignment: .leading, spacing: 10) {
                    choice(need)
                    if model.form.need == need { fields(need).padding(.leading, Self.indent) }
                }
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func choice(_ need: CapabilityFormNeed) -> some View {
        let isChosen = model.form.need == need
        return Button { choose(need) } label: {
            HStack(spacing: 12) {
                Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(isChosen ? Stanford.interactive : Stanford.textTertiary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(CapabilityNewWords.title(need))
                        .font(Stanford.ui(15, weight: isChosen ? .semibold : .regular))
                        .foregroundStyle(Stanford.black)
                    Text(CapabilityNewWords.detail(need)).font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func choose(_ need: CapabilityFormNeed) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { model.change { $0.need = need } }
    }

    @ViewBuilder
    private func fields(_ need: CapabilityFormNeed) -> some View {
        switch need {
        case .nothing: EmptyView()
        case .program: program
        case .account: account
        case .server: CapabilityNewServerField(model: model)
        }
    }

    private var program: some View {
        VStack(alignment: .leading, spacing: 8) {
            CapabilityTextField("Program", prompt: CapabilityNewWords.programHint, text: model.binding(\.program))
                .frame(maxWidth: 340)
            switch model.program {
            case .found(let path): CapabilityNewNote(CapabilityNewWords.programFound(path), mark: .good)
            case .missing: CapabilityNewNote(CapabilityNewWords.programMissing)
            // The page must not jump while a name is typed.
            case .unknown: if !model.form.program.isEmpty { CapabilityNewNote(" ").accessibilityHidden(true) }
            }
        }
    }

    private var account: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(CapabilityNewWords.signInTitle).font(Stanford.ui(14)).foregroundStyle(Stanford.black).fixedSize()
            Picker(CapabilityNewWords.signInTitle, selection: model.binding(\.signIn)) {
                ForEach(CapabilitySignInKind.allCases, id: \.self) { Text(CapabilityNewWords.title($0)).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Text(model.form.signIn == .none
                ? CapabilityNewWords.signInDetailWithoutKey : CapabilityNewWords.signInDetail)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The address or the command of a server, and what it said.
struct CapabilityNewServerField: View {
    let model: CapabilityNewModel
    var startsWithCursor = false

    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                CapabilityTextField(
                    CapabilityNewWords.serverField, prompt: CapabilityNewWords.serverHint,
                    text: model.binding(\.server), onSubmit: model.checkServer
                )
                .focused($isFocused)
                .frame(maxWidth: 480)
                if model.serverCheck == .running {
                    CapabilityQuietButton("Stop", style: .bordered, action: model.stopChecking)
                } else {
                    CapabilityQuietButton("Check", style: .bordered, action: model.checkServer)
                        .disabled(model.form.server.allSatisfy(\.isWhitespace))
                }
            }
            answer
        }
        .onAppear { if startsWithCursor { isFocused = true } }
    }

    @ViewBuilder
    private var answer: some View {
        switch model.serverCheck {
        case .none:
            if CapabilityNewWords.runsCommand(model.form.server) { CapabilityNewNote(CapabilityNewWords.checkRunsCommand) }
        case .running:
            CapabilityNewNote(
                CapabilityNewWords.runsCommand(model.form.server)
                    ? CapabilityNewWords.checking : CapabilityNewWords.checkingAddress,
                mark: .busy
            )
        case .works(let finding):
            let words = CapabilityNewWords.works(tools: finding.tools)
            let keys = CapabilityNewWords.keys(of: [finding.server])
            let notKept = keys.isEmpty ? nil : CapabilityNewWords.notKept(keys)
            VStack(alignment: .leading, spacing: 2) {
                CapabilityNewNote(words, mark: .good)
                if let notKept { CapabilityNewNote(notKept) }
            }
            .onAppear { AccessibilityNotification.Announcement([words, notKept].compactMap { $0 }.joined(separator: " ")).post() }
        case .asksForSignIn(let lastWords):
            let isProgram = model.form.checkedServer?.server.transport == .stdio
            let words = CapabilityNewWords.asksForSignIn(isProgram: isProgram)
            let said = lastWords.map(CapabilityNewWords.lastWords)
            VStack(alignment: .leading, spacing: 2) {
                // An address answered. A program stopped, and whether it works
                // shows only with its key.
                CapabilityNewNote(words, mark: isProgram ? .none : .good)
                if let said { CapabilityNewNote(said).textSelection(.enabled) }
            }
            .onAppear { AccessibilityNotification.Announcement([words, said].compactMap { $0 }.joined(separator: " ")).post() }
        case .failed(let reason):
            CapabilityErrorText(reason.isEmpty ? CapabilityNewWords.didNotAnswer : reason)
        }
    }
}
