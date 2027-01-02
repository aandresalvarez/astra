import SwiftUI

// The parts of a form that opens over the window. They look like its pages.

enum FormLayout {
    static let padding: CGFloat = 24
    /// Between two groups.
    static let groupSpacing: CGFloat = 22
    static let width: CGFloat = 620
    /// The field that gives a form its name.
    static let nameHeight: CGFloat = 36
    static let segmentHeight: CGFloat = 30
    static let smallSegmentHeight: CGFloat = 24
}

// MARK: - Around the form

/// The name of a form and what it is about.
struct FormTitle: View {
    let title: String
    var detail = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(Stanford.pageTitle(22))
                .foregroundStyle(Stanford.black)
                .accessibilityAddTraits(.isHeader)
            if !detail.isEmpty {
                Text(detail)
                    .font(Stanford.ui(14))
                    .foregroundStyle(Stanford.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The scrolling part with the groups.
struct FormBody<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FormLayout.groupSpacing, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, FormLayout.padding)
                .padding(.vertical, 20)
        }
    }
}

/// The buttons at the end of a form, the main one at the right.
struct FormFooter<Buttons: View>: View {
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            buttons()
        }
        .padding(.horizontal, FormLayout.padding)
        .padding(.vertical, 16)
    }
}

extension View {
    /// The surface of the form. Without it the system shows its own gray.
    func formBackground() -> some View {
        background(Stanford.panelBackground)
    }
}

/// A name at the left and its field after it.
struct FormFieldRow<Field: View>: View {
    static var nameWidth: CGFloat { 112 }

    private let name: String
    private let field: Field

    init(_ name: String, @ViewBuilder field: () -> Field) {
        self.name = name
        self.field = field()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(name)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: Self.nameWidth, alignment: .leading)
                .accessibilityHidden(true)
            field
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A name over one card. Its content belongs to the view around it, as in a
/// `GroupBox`: a group does not read a model again once that view has let it go.
struct FormGroup<Trailing: View, Content: View>: View {
    private let title: String
    private let detail: String
    private let trailing: Trailing
    private let content: Content

    /// - Parameter detail: a count beside the name.
    init(
        _ title: String, detail: String = "", @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.detail = detail
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        CapabilityPart(title, detail: detail, trailing: { trailing }) {
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 14)
        }
    }
}

extension FormGroup where Trailing == EmptyView {
    init(_ title: String, detail: String = "", @ViewBuilder content: () -> Content) {
        self.init(title, detail: detail, trailing: { EmptyView() }, content: content)
    }
}

// MARK: - Words

extension View {
    /// What explains a field.
    func formDetail() -> some View {
        font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary)
    }

    /// The name of a field or of a few lines in a group.
    func formName() -> some View {
        font(Stanford.ui(13, weight: .semibold)).foregroundStyle(Stanford.black)
    }
}

// MARK: - Buttons

extension View {
    /// The look of a button, with its words alone.
    func formButton(_ look: CapabilityButtonStyle.Look = .bordered) -> some View {
        labelStyle(.titleOnly).buttonStyle(CapabilityButtonStyle(look: look)).fixedSize()
    }

    /// A switch in the color of the window.
    func formSwitch() -> some View {
        toggleStyle(.switch).controlSize(.small).tint(Stanford.workspaceAccent)
    }
}

/// What a menu with actions stands behind in a form: a button as high as the
/// others, with an arrow.
struct FormMenuLabel: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(Stanford.ui(13, weight: .semibold)).foregroundStyle(Stanford.black)
            Image(systemName: "chevron.down")
                .font(Stanford.ui(9, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .strokeBorder(Color.primary.opacity(Stanford.strokeActive))
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Fields

/// A text in a form. It has no `onSubmit`, which would keep Return from the
/// main button of the form.
struct FormTextField: View {
    private let label: String
    private let prompt: String
    @Binding private var text: String
    private let isCode: Bool
    private let lines: ClosedRange<Int>
    @FocusState private var isFocused: Bool

    /// - Parameter lines: more than one for a field that grows with its text.
    init(
        _ label: String, prompt: String = "", text: Binding<String>, isCode: Bool = false,
        lines: ClosedRange<Int> = 1...1
    ) {
        self.label = label
        self.prompt = prompt
        _text = text
        self.isCode = isCode
        self.lines = lines
    }

    private var axis: Axis { lines.upperBound > 1 ? .vertical : .horizontal }

    var body: some View {
        // With its own color: an example must not look like a value.
        TextField("", text: $text, prompt: Text(prompt).foregroundStyle(Stanford.textTertiary), axis: axis)
            .textFieldStyle(.plain)
            .lineLimit(lines)
            .focused($isFocused)
            .font(isCode ? Stanford.mono(12) : Stanford.ui(13))
            .foregroundStyle(Stanford.black)
            .modifier(CapabilityFieldBox(isFocused: isFocused, height: axis == .vertical ? nil : 30))
            .onTapGesture { isFocused = true }
            .accessibilityLabel(label)
    }
}

extension View {
    /// The look of a field, for a `TextField` with its own name and modifiers.
    /// With `controlSize(.small)` it is as high as the small buttons.
    /// - Parameter grows: for a field that gets higher with its text.
    func formField(isCode: Bool = false, grows: Bool = false) -> some View {
        modifier(FormFieldLook(isCode: isCode, grows: grows))
    }

    /// The same look for a `TextEditor`. Its height is set before.
    /// - Parameter placeholder: what to write here, while nothing is written.
    func formEditor(isCode: Bool = false, placeholder: String? = nil) -> some View {
        modifier(FormEditorLook(isCode: isCode, placeholder: placeholder))
    }

    /// The box of a `TextEditor`, which keeps a few points at each side for
    /// itself. Its text begins where the text of a field does.
    func formEditorBox(isFocused: Bool) -> some View {
        scrollContentBackground(.hidden)
            .padding(.horizontal, -FormEditorLayout.ownInset)
            .modifier(CapabilityFieldBox(isFocused: isFocused, height: nil))
    }
}

private struct FormFieldLook: ViewModifier {
    let isCode: Bool
    let grows: Bool
    @FocusState private var isFocused: Bool
    @Environment(\.controlSize) private var controlSize

    private var isSmall: Bool { controlSize == .small || controlSize == .mini }

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .focused($isFocused)
            .font(isCode ? Stanford.mono(12) : Stanford.ui(isSmall ? 12 : 13))
            .modifier(CapabilityFieldBox(isFocused: isFocused, height: grows ? nil : (isSmall ? 24 : 30)))
            .onTapGesture { isFocused = true }
    }
}

private struct FormEditorLook: ViewModifier {
    let isCode: Bool
    let placeholder: String?
    @FocusState private var isFocused: Bool

    private var font: Font { isCode ? Stanford.mono(12) : Stanford.ui(13) }

    func body(content: Content) -> some View {
        content
            .font(font)
            .focused($isFocused)
            .formEditorBox(isFocused: isFocused)
            .overlay(alignment: .topLeading) {
                if let placeholder {
                    Text(placeholder)
                        .font(font)
                        .foregroundStyle(Stanford.textTertiary)
                        .padding(.horizontal, CapabilityFieldBox.inset)
                        .padding(.vertical, CapabilityFieldBox.textInset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

enum FormEditorLayout {
    static let ownInset: CGFloat = 5
}

// MARK: - A few values

/// One out of a few values, all of them in sight. With `controlSize(.small)`
/// it is as high as the small buttons.
struct FormChoice<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let values: [Value]
    let name: (Value) -> String
    @Environment(\.controlSize) private var controlSize

    init(_ title: String, selection: Binding<Value>, values: [Value], name: @escaping (Value) -> String) {
        self.title = title
        _selection = selection
        self.values = values
        self.name = name
    }

    private var isSmall: Bool { controlSize == .small || controlSize == .mini }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(values, id: \.self) { value in segment(value, isSelected: value == selection) }
        }
        .padding(2)
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .strokeBorder(Color.primary.opacity(Stanford.strokeActive))
        }
        // As a button: only for a person who moves through controls with Tab.
        .focusable(interactions: .activate)
        .onKeyPress(.leftArrow) { move(by: -1) }
        .onKeyPress(.rightArrow) { move(by: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func segment(_ value: Value, isSelected: Bool) -> some View {
        Button { selection = value } label: {
            Text(name(value))
                .font(Stanford.ui(isSmall ? 12 : 13, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Stanford.workspaceAccent : Stanford.black)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(
                    maxWidth: .infinity,
                    minHeight: (isSmall ? FormLayout.smallSegmentHeight : FormLayout.segmentHeight) - 4
                )
                .background(
                    isSelected ? Stanford.workspaceAccent.opacity(Stanford.fillTint) : .clear,
                    in: RoundedRectangle(
                        cornerRadius: Stanford.nestedRadius(outer: Stanford.radiusMedium, inset: 2), style: .continuous
                    )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func move(by offset: Int) -> KeyPress.Result {
        guard let next = Self.value(after: selection, by: offset, in: values) else { return .ignored }
        selection = next
        return .handled
    }

    /// It stops at both ends, as the control of macOS.
    static func value(after value: Value, by offset: Int, in values: [Value]) -> Value? {
        guard let index = values.firstIndex(of: value), values.indices.contains(index + offset) else { return nil }
        return values[index + offset]
    }
}

// MARK: - On or off

extension View {
    /// A checkbox in the color of the window.
    func formCheckbox() -> some View { toggleStyle(FormCheckboxStyle()) }
}

/// The box stands at the first line of what it is about, and that whole text
/// can be pressed. With `controlSize(.small)` it fits text of 11 points.
struct FormCheckboxStyle: ToggleStyle {
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            // `.top`, not a baseline: text that can be selected, and it is when
            // a view around allows it, never ends the layout of a baseline.
            HStack(alignment: .top, spacing: 8) {
                FormCheckMark(isOn: configuration.isOn)
                    .padding(.top, controlSize == .small ? 0 : 1)
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
    }
}

/// The box alone, also for a row that is chosen together with others.
struct FormCheckMark: View {
    let isOn: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 4, style: .continuous) }

    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Stanford.workspaceTileText)
            .opacity(isOn ? 1 : 0)
            .frame(width: 15, height: 15)
            .background(isOn ? Stanford.workspaceAccent : .clear, in: shape)
            .overlay { if !isOn { shape.strokeBorder(Color.primary.opacity(Stanford.strokeFocus)) } }
            .accessibilityHidden(true)
    }
}

// MARK: - A part that opens

extension View {
    /// A part that opens and closes, with the same arrow everywhere.
    /// - Parameter rowInset: set for a row of a card. The whole row can be
    ///   pressed, and what it opens goes from one side of the card to the other.
    func formDisclosure(rowInset: CGFloat? = nil) -> some View {
        disclosureGroupStyle(FormDisclosureStyle(rowInset: rowInset))
    }
}

/// The whole line opens the part, and its card is as wide as the form. With
/// `controlSize(.small)` the arrow fits text of 10 or 11 points.
struct FormDisclosureStyle: DisclosureGroupStyle {
    /// From the side of the line to its words: the arrow and the gap.
    static let labelInset: CGFloat = 19

    var rowInset: CGFloat?
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: rowInset == nil ? 10 : 0) {
            Button { configuration.isExpanded.toggle() } label: {
                // The arrow stands at the first line of a title, and in the middle of
                // a row. `.top`, not a baseline, as for the checkbox.
                HStack(alignment: rowInset == nil ? .top : .center, spacing: 7) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(Stanford.ui(10, weight: .semibold))
                        .foregroundStyle(Stanford.textSecondary)
                        .frame(width: 12, height: controlSize == .small ? 14 : 17)
                        .accessibilityHidden(true)
                    configuration.label
                }
                .padding(.horizontal, rowInset ?? 0)
                .frame(maxWidth: rowInset == nil ? nil : .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Open" : "Closed")
            if configuration.isExpanded { configuration.content }
        }
    }
}
