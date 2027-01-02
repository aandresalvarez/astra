import AppKit
import SwiftUI

/// A day or a time in a form, in the box of a text field.
///
/// The field of macOS is inside, without its frame and its arrows: it writes
/// the date as the region of the Mac does, and a person types in it, or moves
/// through its parts with the arrow keys, as anywhere else.
struct FormDateField: View {
    enum Part { case day, time }

    private let title: String
    private let part: Part
    @Binding private var selection: Date
    private let firstDate: Date?
    @State private var steps = FormDateSteps()
    @FocusState private var isFocused: Bool

    /// - Parameter firstDate: nothing before it can be chosen.
    init(_ title: String, _ part: Part, selection: Binding<Date>, from firstDate: Date? = nil) {
        self.title = title
        self.part = part
        _selection = selection
        self.firstDate = firstDate
    }

    var body: some View {
        HStack(spacing: 4) {
            FormDatePicker(title: title, part: part, selection: $selection, firstDate: firstDate, steps: steps)
                .focused($isFocused)
                // The part that is chosen has the accent of the Mac behind it, and no
                // setting of the field changes that. Gray goes with the app.
                .grayscale(1)
            // The mark of a `MenuField`, with a place to press on each half.
            Image(systemName: "chevron.up.chevron.down")
                .font(Stanford.ui(9, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
                .accessibilityHidden(true)
                .frame(width: 18, height: 28)
                .overlay {
                    VStack(spacing: 0) {
                        half("Increase") { steps.take(.up) }
                        half("Decrease") { steps.take(.down) }
                    }
                }
                .padding(.trailing, -5)
        }
        .modifier(CapabilityFieldBox(isFocused: isFocused))
        .fixedSize()
        .onTapGesture { isFocused = true }
    }

    private func half(_ verb: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Color.clear.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .buttonRepeatBehavior(.enabled)
            .focusable(false)
            .accessibilityLabel("\(verb) \(title.lowercased())")
    }
}

/// The arrows beside the field. They do what the arrow keys do in it: the part
/// that is chosen goes up or down.
@MainActor
final class FormDateSteps {
    enum Direction { case up, down }

    weak var picker: NSDatePicker?

    func take(_ direction: Direction) {
        guard let picker, let window = picker.window, picker.isEnabled else { return }
        if window.firstResponder !== picker { window.makeFirstResponder(picker) }
        let (key, code) = direction == .up ? (NSUpArrowFunctionKey, 126) : (NSDownArrowFunctionKey, 125)
        guard let character = UnicodeScalar(key).map(String.init) else { return }
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: UInt16(code)
        )
        if let event { picker.keyDown(with: event) }
    }
}

private struct FormDatePicker: NSViewRepresentable {
    let title: String
    let part: FormDateField.Part
    @Binding var selection: Date
    let firstDate: Date?
    let steps: FormDateSteps

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .textField
        picker.datePickerElements = part == .day ? .yearMonthDay : .hourMinute
        picker.isBezeled = false
        picker.isBordered = false
        picker.drawsBackground = false
        // The box around it shows the focus.
        picker.focusRingType = .none
        picker.target = context.coordinator
        picker.action = #selector(Coordinator.change)
        picker.setAccessibilityLabel(title)
        steps.picker = picker
        return picker
    }

    func updateNSView(_ picker: NSDatePicker, context: Context) {
        context.coordinator.selection = $selection
        picker.isEnabled = context.environment.isEnabled
        let font = Stanford.nsFont(13)
        if picker.font != font { picker.font = font }
        if picker.minDate != firstDate { picker.minDate = firstDate }
        if picker.dateValue != selection { picker.dateValue = selection }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSDatePicker, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<Date>

        init(selection: Binding<Date>) { self.selection = selection }

        @objc func change(_ picker: NSDatePicker) { selection.wrappedValue = picker.dateValue }
    }
}
