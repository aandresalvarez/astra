import SwiftUI

/// The frame of every notice: a mark, two lines, a button, and below them what
/// the step needs.
struct CapabilityRepairCard<Trailing: View, Below: View>: View {
    let words: CapabilityRepairWords
    let mark: CapabilityRepairMark
    var isRow = false
    /// Opens the page of what is broken. Nil: the text is only text.
    var onOpen: (() -> Void)?
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let below: () -> Below

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: CapabilityRepairMetrics.markSpacing) {
                if let onOpen {
                    Button(action: onOpen) { text.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens its page")
                } else {
                    text
                }
                trailing()
            }
            below()
                .padding(.leading, CapabilityRepairMetrics.markWidth + CapabilityRepairMetrics.markSpacing)
        }
        .padding(.horizontal, isRow ? 0 : 14)
        .padding(.vertical, isRow ? 11 : 10)
        .frame(maxWidth: .infinity, minHeight: isRow ? 56 : nil, alignment: .leading)
        .background {
            if !isRow {
                RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous).fill(Stanford.cardBackground)
            }
        }
        .overlay {
            if !isRow {
                RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
                    .strokeBorder(mark.color.opacity(Stanford.strokeFocus))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var text: some View {
        HStack(spacing: CapabilityRepairMetrics.markSpacing) {
            Image(systemName: mark.symbolName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(mark.color)
                .frame(width: CapabilityRepairMetrics.markWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(words.title)
                    .font(Stanford.ui(isRow ? 15 : 14, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                if !words.detail.isEmpty {
                    Text(words.detail)
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
        }
    }
}

enum CapabilityRepairMetrics {
    static let markWidth: CGFloat = 20
    static let markSpacing: CGFloat = 12
    static let controlHeight: CGFloat = 30
}

/// The one button that goes on with the repair.
struct CapabilityRepairPrimaryButton: View {
    let title: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(isEnabled ? Stanford.workspaceTileText : Stanford.textTertiary)
                .padding(.horizontal, 12)
                .frame(height: CapabilityRepairMetrics.controlHeight)
                .background(
                    isEnabled ? Stanford.workspaceAccent : Color.primary.opacity(Stanford.fillTint),
                    in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

struct CapabilityRepairCancelButton: View {
    let action: () -> Void

    var body: some View {
        Button("Cancel") { action() }
            .buttonStyle(.plain)
            .font(Stanford.ui(13, weight: .medium))
            .foregroundStyle(Stanford.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: CapabilityRepairMetrics.controlHeight)
            .contentShape(Rectangle())
            .fixedSize()
    }
}

struct CapabilityRepairHideButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Hide until a task needs it")
        .accessibilityLabel("Hide this notice")
    }
}

/// The whole command, before it runs. The person can select it.
struct CapabilityRepairCommand: View {
    let command: String

    var body: some View {
        Text(command)
            .font(.custom("RobotoMono-Regular", size: 13))
            .foregroundStyle(Stanford.black)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: CapabilityRepairMetrics.controlHeight, alignment: .leading)
            .background(
                Color.primary.opacity(0.055),
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .accessibilityLabel("Command: \(command)")
    }
}

/// The confirm step: what it needs, and the two buttons beside it, or below it
/// where the column is narrow.
struct CapabilityRepairConfirmRow<Input: View>: View {
    let title: String
    var isReady = true
    let minimumInputWidth: CGFloat
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @ViewBuilder let input: () -> Input

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 8) {
                input().frame(minWidth: minimumInputWidth, idealWidth: minimumInputWidth, maxWidth: .infinity)
                buttons
            }
            VStack(alignment: .trailing, spacing: 8) {
                input()
                HStack(spacing: 8) { buttons }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        CapabilityRepairCancelButton(action: onCancel)
        CapabilityRepairPrimaryButton(title, action: onConfirm).disabled(!isReady)
    }
}

/// What the person typed for a new key, until it is saved. A service can show a
/// key only once, so a save that was refused must not take it away.
struct CapabilityRepairKeyEntry: Equatable {
    var values: [String: String] = [:]
    /// Why the last save was refused, for the person.
    private(set) var refusal: String?

    /// - Parameter save: returns nil when everything is saved.
    mutating func save(_ fields: [CapabilityRepairField], with save: ([String: String]) -> String?) {
        guard CapabilityRepairKeyForm.isComplete(values, fields: fields) else { return }
        refusal = save(CapabilityRepairKeyForm.cleaned(values, fields: fields))
        if refusal == nil { values = [:] }
    }
}

/// The fields for a new key. What the person types lives here and nowhere else:
/// it is gone when the step is.
struct CapabilityRepairKeyForm: View {
    let fields: [CapabilityRepairField]
    let onCancel: () -> Void
    /// Returns why it could not be saved, or nil.
    let onSave: ([String: String]) -> String?

    @State private var entry = CapabilityRepairKeyEntry()

    var body: some View {
        CapabilityRepairConfirmRow(
            title: "Save key", isReady: Self.isComplete(entry.values, fields: fields), minimumInputWidth: 300,
            onCancel: onCancel, onConfirm: save
        ) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(fields) { field in
                    SecretEntryField(
                        field.label, text: text(of: field),
                        startsRevealed: !field.isSecret, hidesValuesNotTyped: field.isSecret
                    )
                    .font(Stanford.ui(13))
                    .accessibilityLabel(field.label)
                }
                if let refusal = entry.refusal { CapabilityErrorText(refusal) }
            }
            .onSubmit(save)
        }
    }

    static func isComplete(_ values: [String: String], fields: [CapabilityRepairField]) -> Bool {
        fields.allSatisfy { !trimmed(values[$0.key]).isEmpty }
    }

    static func cleaned(_ values: [String: String], fields: [CapabilityRepairField]) -> [String: String] {
        Dictionary(fields.map { ($0.key, trimmed(values[$0.key])) }, uniquingKeysWith: { first, _ in first })
    }

    private static func trimmed(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func text(of field: CapabilityRepairField) -> Binding<String> {
        Binding(get: { entry.values[field.key] ?? "" }, set: { entry.values[field.key] = $0 })
    }

    private func save() {
        // The save changes what this view shows, so it works on a copy.
        var next = entry
        next.save(fields, with: onSave)
        entry = next
    }
}
