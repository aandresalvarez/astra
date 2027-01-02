import SwiftUI
import ASTRACore

/// How a credential is shown while someone is typing it.
///
/// Entry is visible unless the person hides it. A masked field gives no way to
/// see a mistyped value, and the values that go wrong are the ones a person can
/// check by eye: Jira keeps `JIRA_EMAIL` beside its API token as a Keychain
/// "secret" although it is an address, and a typo in it surfaced only when the
/// save was refused or the connection test failed. This is about what is being
/// typed right now; stored values stay masked behind each section's own eye,
/// except identifiers such as that email (`isIdentifierKey`).
enum SecretEntryPresentation {
    static let startsRevealed = true

    /// Whether a stored value is an identity, not a credential: an address or
    /// a login name, which the person needs to read back to know it was saved
    /// right. Decided from the key name, and never for a name that also says
    /// token, secret, password and so on (`RunSecretRedaction` owns that list),
    /// so `JIRA_EMAIL` reads in the clear while `JIRA_EMAIL_TOKEN` stays masked.
    static func isIdentifierKey(_ key: String) -> Bool {
        let upper = key.trimmingCharacters(in: .whitespaces).uppercased()
        guard !RunSecretRedaction.isSecretKey(upper) else { return false }
        return ["EMAIL", "USERNAME"].contains { upper == $0 || upper.hasSuffix("_" + $0) }
    }

    static func toggleSystemImage(isRevealed: Bool) -> String {
        isRevealed ? "eye.slash" : "eye"
    }

    static func toggleHelp(isRevealed: Bool) -> String {
        isRevealed ? "Hide value" : "Show value"
    }
}

/// One-line field for typing a credential: plain text by default, with an eye
/// to hide it (screen sharing, a shoulder behind you).
///
/// Every place that takes a credential from the keyboard uses this rather than
/// a bare `SecureField`, so the behaviour cannot drift between screens;
/// `SecretEntryFitnessTests` fails the build if one reappears.
struct SecretEntryField: View {
    /// The eye is inside of the box. `plain`: the screen draws the box.
    enum Look { case boxed, plain }

    private let prompt: String
    private let look: Look
    private let hidesValuesNotTyped: Bool
    @Binding private var text: String
    @State private var isRevealed: Bool
    @FocusState private var isFocused: Bool
    @Environment(\.controlSize) private var controlSize

    private var height: CGFloat { controlSize == .small || controlSize == .mini ? 24 : 30 }

    /// `hidesValuesNotTyped`: a value that is already there when the field
    /// appears, or arrives while nobody is typing, came out of storage (a setup
    /// copied from another workspace), not from the keyboard. Only what the
    /// person types is shown by default; pass `false` for identifiers.
    init(
        _ prompt: String,
        text: Binding<String>,
        startsRevealed: Bool = SecretEntryPresentation.startsRevealed,
        hidesValuesNotTyped: Bool = true,
        look: Look = .boxed
    ) {
        self.prompt = prompt
        self.look = look
        self.hidesValuesNotTyped = hidesValuesNotTyped
        self._text = text
        let prefilled = hidesValuesNotTyped && !text.wrappedValue.isEmpty
        self._isRevealed = State(initialValue: startsRevealed && !prefilled)
    }

    @ViewBuilder
    var body: some View {
        switch look {
        case .boxed:
            content
                .modifier(CapabilityFieldBox(isFocused: isFocused, height: height))
                .onTapGesture { isFocused = true }
        case .plain: content
        }
    }

    private var content: some View {
        HStack(spacing: 6) {
            field
                .textFieldStyle(.plain)
                // A visible value is otherwise open to spelling correction and
                // text replacement, which would silently rewrite a token or an
                // address; `SecureField` never allowed either.
                .autocorrectionDisabled()
                .focused($isFocused)
                .onChange(of: text) { old, new in
                    if hidesValuesNotTyped, isRevealed, !isFocused, old.isEmpty, !new.isEmpty {
                        isRevealed = false
                    }
                }

            Button {
                isRevealed.toggle()
                // Swapping the field drops keyboard focus along with the old
                // one; keep the caret so the person can carry on typing.
                isFocused = true
            } label: {
                Image(systemName: SecretEntryPresentation.toggleSystemImage(isRevealed: isRevealed))
                    .font(Stanford.ui(12))
                    .foregroundStyle(Stanford.coolGrey)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(SecretEntryPresentation.toggleHelp(isRevealed: isRevealed))
            .accessibilityLabel(SecretEntryPresentation.toggleHelp(isRevealed: isRevealed))
        }
    }

    /// With its own color: a prompt must not look like a value.
    private var styledPrompt: Text { Text(prompt).foregroundStyle(Stanford.textTertiary) }

    @ViewBuilder
    private var field: some View {
        if isRevealed {
            TextField(prompt, text: $text, prompt: styledPrompt)
        } else {
            SecureField(prompt, text: $text, prompt: styledPrompt)
        }
    }
}
