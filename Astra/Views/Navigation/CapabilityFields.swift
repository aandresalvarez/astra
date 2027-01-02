import AppKit
import SwiftUI

// MARK: - What a field holds

/// The text of a field that saves on purpose. It keeps what was typed until it
/// is saved, also when the save fails.
struct CapabilityFieldDraft: Equatable {
    static let requiredMessage = "This cannot be empty. Press Escape for the value from before."

    private(set) var saved: String
    var text: String { didSet { if text != oldValue { error = nil } } }
    private(set) var error: String?

    init(_ saved: String) {
        self.saved = saved
        text = saved
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isChanged: Bool { trimmed != saved }

    /// The value changed somewhere else. What the person is typing stays.
    mutating func receive(_ value: String) {
        let keepsText = isChanged
        saved = value
        if !keepsText { text = value }
    }

    mutating func restore() {
        text = saved
        error = nil
    }

    /// Saves a changed text. `save` gives back the sentence to show, or nil when
    /// it worked. An unchanged text is not saved again.
    mutating func commit(isRequired: Bool, save: (String) -> String?) {
        let value = trimmed
        guard value != saved else { return restore() }
        if isRequired, value.isEmpty {
            error = Self.requiredMessage
        } else if let message = save(value) {
            error = message
        } else {
            saved = value
            text = value
        }
    }
}

// MARK: - Text

/// A text field with the look of the pages.
struct CapabilityTextField: View {
    private let label: String
    private let prompt: String
    @Binding private var text: String
    /// Nil for one line. Option-Return starts a new one, because Return saves.
    private let lines: ClosedRange<Int>?
    private let onSubmit: () -> Void
    @FocusState private var isFocused: Bool

    init(
        _ label: String, prompt: String = "", text: Binding<String>, lines: ClosedRange<Int>? = nil,
        onSubmit: @escaping () -> Void = {}
    ) {
        self.label = label
        self.prompt = prompt
        _text = text
        self.lines = lines
        self.onSubmit = onSubmit
    }

    var body: some View {
        // With its own color: an example must not look like a value.
        TextField(
            "", text: $text, prompt: Text(prompt).foregroundStyle(Stanford.textTertiary),
            axis: lines == nil ? .horizontal : .vertical
        )
            .lineLimit(lines ?? 1...1)
            .textFieldStyle(.plain)
            .autocorrectionDisabled()
            .focused($isFocused)
            .onSubmit(onSubmit)
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.black)
            .modifier(CapabilityFieldBox(isFocused: isFocused, height: lines == nil ? 30 : nil))
            .onTapGesture { isFocused = true }
            .accessibilityLabel(label)
    }
}

/// The box around the text of a field, for a plain text and for a key.
struct CapabilityFieldBox: ViewModifier {
    static let inset: CGFloat = 10
    /// Above and under a text with more than one line.
    static let textInset: CGFloat = 7

    let isFocused: Bool
    /// Nil: as high as the text.
    var height: CGFloat? = 30

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Self.inset)
            .padding(.vertical, height == nil ? Self.textInset : 0)
            .frame(height: height)
            .background(
                Stanford.composerSurfaceFocused,
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .contentShape(Rectangle())
            .overlay {
                RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                    .strokeBorder(
                        isFocused ? Stanford.focusRing : Color.primary.opacity(Stanford.strokeActive),
                        lineWidth: isFocused ? Stanford.strokeFocusWidth : 1
                    )
            }
    }
}

/// A field that saves with Return, or when the person leaves it after a change.
/// Escape gives the saved value back.
struct CapabilityCommitField: View {
    private let label: String
    private let prompt: String
    private let value: String
    private let isRequired: Bool
    private let lines: ClosedRange<Int>?
    private let save: (String) -> String?
    private let onLateFailure: (String) -> Void

    @State private var draft: CapabilityFieldDraft
    @FocusState private var isFocused: Bool

    /// - Parameters:
    ///   - save: gives back the sentence to show under the field, or nil when it
    ///     worked. What was typed stays after a failure.
    ///   - onLateFailure: the page closed over a changed field and its save
    ///     failed, so the field cannot say it any more.
    init(
        _ label: String, prompt: String = "", value: String, isRequired: Bool = true, lines: ClosedRange<Int>? = nil,
        save: @escaping (String) -> String?, onLateFailure: @escaping (String) -> Void = { _ in }
    ) {
        self.label = label
        self.prompt = prompt
        self.value = value
        self.isRequired = isRequired
        self.lines = lines
        self.save = save
        self.onLateFailure = onLateFailure
        _draft = State(initialValue: CapabilityFieldDraft(value))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CapabilityTextField(label, prompt: prompt, text: $draft.text, lines: lines, onSubmit: commit)
                .focused($isFocused)
                .onKeyPress(.escape) {
                    guard draft.isChanged || draft.error != nil, !CapabilityInput.isComposing else { return .ignored }
                    draft.restore()
                    return .handled
                }
            if let error = draft.error { CapabilityErrorText(error) }
        }
        .onChange(of: isFocused) { if !isFocused { commit() } }
        .onChange(of: value) { draft.receive(value) }
        .onDisappear(perform: leave)
    }

    private func commit() { draft.commit(isRequired: isRequired, save: save) }

    /// A click on a link does not take the keyboard from a field, so the page
    /// can close while a change is still in it.
    private func leave() {
        guard draft.isChanged else { return }
        var last = draft
        last.commit(isRequired: isRequired, save: save)
        // A field left empty keeps the value from before.
        if let error = last.error, error != CapabilityFieldDraft.requiredMessage { onLateFailure(error) }
    }
}

@MainActor
enum CapabilityInput {
    /// While an input method composes, the arrows and Escape belong to it.
    static var isComposing: Bool {
        (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }
}

// MARK: - Key

/// The app's own field for a key, with the look of the other fields.
struct CapabilitySecretField: View {
    private let label: String
    private let prompt: String
    @Binding private var text: String
    @FocusState private var isFocused: Bool

    init(_ label: String, prompt: String = "", text: Binding<String>) {
        self.label = label
        self.prompt = prompt
        _text = text
    }

    var body: some View {
        SecretEntryField(prompt, text: $text, look: .plain)
            .focused($isFocused)
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.black)
            .modifier(CapabilityFieldBox(isFocused: isFocused))
            .accessibilityLabel(label)
    }
}

/// A new key. What is typed lives here and nowhere else, and it is gone after a
/// save, a cancel, and when the field leaves the screen. Saved empty, a value
/// that is not required goes away.
struct CapabilityKeyField: View {
    private let label: String
    private let prompt: String
    private let saveTitle: String
    private let isRequired: Bool
    private let save: (String) -> String?
    private let cancel: () -> Void

    @State private var text = ""
    @State private var error: String?
    @FocusState private var isFocused: Bool

    init(
        _ label: String, prompt: String = "", saveTitle: String = "Save key", isRequired: Bool = true,
        save: @escaping (String) -> String?, cancel: @escaping () -> Void
    ) {
        self.label = label
        self.prompt = prompt
        self.saveTitle = saveTitle
        self.isRequired = isRequired
        self.save = save
        self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CapabilitySecretField(label, prompt: prompt, text: $text)
                .focused($isFocused)
                .onSubmit(submit)
                .onKeyPress(.escape) {
                    guard !CapabilityInput.isComposing else { return .ignored }
                    close()
                    return .handled
                }
            if let error { CapabilityErrorText(error) }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                CapabilityQuietButton("Cancel", action: close)
                CapabilityPrimaryButton(saveTitle, action: submit).disabled(!canSave)
            }
        }
        .onChange(of: text) { error = nil }
        .onAppear { isFocused = true }
        .onDisappear { text = "" }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !isRequired || !trimmed.isEmpty }

    private func submit() {
        guard canSave else { return }
        if let message = save(trimmed) {
            error = message
        } else {
            text = ""
        }
    }

    private func close() {
        text = ""
        error = nil
        cancel()
    }
}

// MARK: - Buttons and messages

/// The one filled button of a page.
struct CapabilityPrimaryButton: View {
    private let title: String
    private let isBusy: Bool
    private let action: () -> Void

    init(_ title: String, isBusy: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.isBusy = isBusy
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isBusy { ProgressView().controlSize(.mini) }
                Text(title)
            }
        }
        .buttonStyle(CapabilityButtonStyle(look: .primary))
        .disabled(isBusy)
        .fixedSize()
    }
}

/// The look of a button with words, for any `Button`. With
/// `controlSize(.small)` it fits in a row of a list or under a field.
struct CapabilityButtonStyle: ButtonStyle {
    /// A verb is only its words, in the color of what can be pressed.
    enum Look { case primary, bordered, plain, destructive, verb }

    var look: Look
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    private var isSmall: Bool { controlSize == .small || controlSize == .mini }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Stanford.ui(isSmall ? 12 : 13, weight: .semibold))
            .foregroundStyle(textColor)
            .padding(.horizontal, look == .verb ? 0 : (isSmall ? 10 : 12))
            .frame(height: look == .verb ? 22 : (isSmall ? 24 : 30))
            .background(fill, in: shape)
            .overlay { if let edge { shape.strokeBorder(edge) } }
            .contentShape(Rectangle())
            // The filled one has its own colors for a button that is off.
            .opacity(configuration.isPressed ? 0.8 : (isEnabled || look == .primary ? 1 : 0.5))
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous) }

    private var textColor: Color {
        switch look {
        case .primary: isEnabled ? Stanford.workspaceTileText : Stanford.textTertiary
        case .bordered, .plain: Stanford.black
        case .destructive: Stanford.statusError
        case .verb: Stanford.workspaceAccent
        }
    }

    private var fill: Color {
        guard look == .primary else { return .clear }
        return isEnabled ? Stanford.workspaceAccent : Color.primary.opacity(Stanford.fillTint)
    }

    private var edge: Color? {
        switch look {
        case .bordered: Color.primary.opacity(Stanford.strokeActive)
        case .destructive: Stanford.statusError.opacity(Stanford.strokeFocus)
        case .primary, .plain, .verb: nil
        }
    }
}

/// A button next to the filled one, or alone at the end of a row.
struct CapabilityQuietButton: View {
    private let title: String
    private let style: CapabilityButtonStyle.Look
    private let action: () -> Void

    init(_ title: String, style: CapabilityButtonStyle.Look = .plain, action: @escaping () -> Void) {
        self.title = title
        self.style = style
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .buttonStyle(CapabilityButtonStyle(look: style))
            .fixedSize()
    }
}

/// Why something was not saved. It says so to VoiceOver too.
struct CapabilityErrorText: View {
    private let message: String

    init(_ message: String) { self.message = message }

    var body: some View {
        Text(message)
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.statusError)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { AccessibilityNotification.Announcement(message).post() }
    }
}

/// The question before something is removed. It says who loses it.
struct CapabilityQuestion: View {
    let question: String
    let effects: String
    let verb: String
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        WorkspacePageCard {
            CapabilityFormRowLayout(valueWidth: nil) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(question).font(Stanford.ui(15, weight: .semibold))
                    Text(effects).font(Stanford.ui(13))
                }
                .foregroundStyle(Stanford.black)
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    CapabilityQuietButton("Cancel", style: .bordered, action: cancel)
                        .keyboardShortcut(.cancelAction)
                    CapabilityQuietButton(verb, style: .destructive, action: confirm)
                }
            }
            .padding(.vertical, 12)
        }
        .accessibilityElement(children: .contain)
    }
}
