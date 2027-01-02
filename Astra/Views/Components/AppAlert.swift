import AppKit
import SwiftUI

/// A question or a message that stops the window until it is answered.
/// `.appAlert` shows it in the look of the app, as a sheet.
struct AppAlert {
    /// A line to type in, such as a new name.
    struct Field {
        let name: String
        let text: Binding<String>
    }

    let title: String
    let message: String?
    let field: Field?
    let buttons: [AppAlertButton]

    init(
        _ title: String, _ message: String? = nil, field: Field? = nil,
        @AppAlertButtons buttons: () -> [AppAlertButton] = { [.ok] }
    ) {
        self.title = title
        self.message = message
        self.field = field
        self.buttons = buttons()
    }

    /// What Return presses. Never by itself something that cannot be undone.
    var defaultButton: AppAlertButton? {
        buttons.first(where: \.isDefault) ?? buttons.first { $0.role == nil } ?? (buttons.count == 1 ? buttons[0] : nil)
    }

    /// What Escape presses.
    var cancelButton: AppAlertButton? { buttons.first { $0.role == .cancel } }

    /// From left to right: the way out first, and last what Return presses.
    var row: [AppAlertButton] {
        let last = defaultButton
        let others = buttons.filter { $0.id != last?.id }
        return others.filter { $0.role == .cancel } + others.filter { $0.role == .destructive }
            + others.filter { $0.role == nil }.reversed() + [last].compactMap { $0 }
    }

    func key(of button: AppAlertButton) -> KeyboardShortcut? {
        if let shortcut = button.shortcut { return shortcut }
        if button.id == defaultButton?.id { return .defaultAction }
        return button.id == cancelButton?.id ? .cancelAction : nil
    }
}

/// One answer. The alert closes by itself after the action.
struct AppAlertButton: Identifiable {
    let id = UUID()
    let title: String
    let role: ButtonRole?
    /// Set it only to move Return away from the first button without a role.
    let isDefault: Bool
    let shortcut: KeyboardShortcut?
    let accessibilityID: String?
    let action: @MainActor () -> Void

    init(
        _ title: String, role: ButtonRole? = nil, isDefault: Bool = false, shortcut: KeyboardShortcut? = nil,
        accessibilityID: String? = nil, action: @escaping @MainActor () -> Void = {}
    ) {
        self.title = title
        self.role = role
        self.isDefault = isDefault
        self.shortcut = shortcut
        self.accessibilityID = accessibilityID
        self.action = action
    }

    static var ok: AppAlertButton { AppAlertButton("OK", role: .cancel) }
    static var cancel: AppAlertButton { AppAlertButton("Cancel", role: .cancel) }
}

@resultBuilder
enum AppAlertButtons {
    static func buildExpression(_ button: AppAlertButton) -> [AppAlertButton] { [button] }
    static func buildBlock(_ parts: [AppAlertButton]...) -> [AppAlertButton] { parts.flatMap { $0 } }
    static func buildOptional(_ part: [AppAlertButton]?) -> [AppAlertButton] { part ?? [] }
    static func buildEither(first part: [AppAlertButton]) -> [AppAlertButton] { part }
    static func buildEither(second part: [AppAlertButton]) -> [AppAlertButton] { part }
}

// MARK: - In a window

extension View {
    func appAlert(isPresented: Binding<Bool>, _ alert: @escaping () -> AppAlert) -> some View {
        modifier(AppAlertPresentation(isPresented: isPresented, alert: alert))
    }

    /// Shown while there is an item. Every answer clears it, after its action.
    func appAlert<Item>(item: Binding<Item?>, _ alert: @escaping (Item) -> AppAlert) -> some View {
        modifier(AppAlertPresentation(
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
            alert: { item.wrappedValue.map(alert) }
        ))
    }
}

private struct AppAlertPresentation: ViewModifier {
    /// The words on screen while the sheet goes away: what they came from is
    /// cleared by then.
    private final class Kept { var alert: AppAlert? }

    let isPresented: Binding<Bool>
    let alert: () -> AppAlert?

    @State private var kept = Kept()

    func body(content: Content) -> some View {
        let shown = isPresented.wrappedValue ? alert() : nil
        if let shown { kept.alert = shown }
        return content.sheet(isPresented: isPresented) {
            if let alert = shown ?? kept.alert {
                AppAlertCard(alert: alert) { button in
                    // The second of two quick presses finds the alert answered.
                    guard isPresented.wrappedValue else { return }
                    button.action()
                    isPresented.wrappedValue = false
                }
                .interactiveDismissDisabled()
            }
        }
    }
}

// MARK: - The look

struct AppAlertCard: View {
    static let width: CGFloat = 420
    /// A longer message scrolls.
    static let maxMessageHeight: CGFloat = 320

    let alert: AppAlert
    let press: (AppAlertButton) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: alert.title)
                    .font(Stanford.pageTitle(18))
                    .foregroundStyle(Stanford.black)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let message = alert.message, !message.isEmpty { words(message) }
            }
            if let field = alert.field {
                // The field keeps Return, so the button never gets the key from it.
                CapabilityTextField(field.name, text: field.text) { alert.defaultButton.map(press) }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons(alert.row) }
                VStack(alignment: .trailing, spacing: 8) { buttons(alert.row.reversed()) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .background { escape }
        }
        .padding(24)
        .frame(width: Self.width)
        .background(Stanford.panelBackground)
        // Also over the green frame, which is dark in both modes.
        .workspaceContentScheme()
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private func words(_ message: String) -> some View {
        ScrollView(.vertical) {
            Text(verbatim: message)
                .font(Stanford.ui(14))
                .foregroundStyle(Stanford.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: Self.maxMessageHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func buttons(_ buttons: [AppAlertButton]) -> some View {
        ForEach(buttons) { button in
            label(of: button)
                .keyboardShortcut(alert.key(of: button))
                .accessibilityIdentifier(button.accessibilityID ?? "")
        }
    }

    @ViewBuilder
    private func label(of button: AppAlertButton) -> some View {
        if button.id == alert.defaultButton?.id {
            CapabilityPrimaryButton(button.title) { press(button) }
        } else {
            CapabilityQuietButton(button.title, style: button.role == .destructive ? .destructive : .bordered) { press(button) }
        }
    }

    /// For a way out that has another key already, such as a lone OK.
    @ViewBuilder
    private var escape: some View {
        if let button = alert.cancelButton, alert.key(of: button) != .cancelAction {
            Button("") { press(button) }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - For code that waits for the answer

extension AppAlert {
    /// How the code waits. A test brings its own: when the modal loop of AppKit
    /// ends, it also stops the run loop under it, and the process of a test
    /// takes that for its end.
    struct Waiting {
        var start: @MainActor (NSWindow) -> Void = { NSApp.runModal(for: $0) }
        var stop: @MainActor () -> Void = { NSApp.stopModal() }
    }

    /// Shows the alert, waits, and runs the action of the answer. For what
    /// cannot go on without one, such as quitting. Over a window it is a sheet.
    @MainActor
    func runModal(over window: NSWindow? = NSApp.mainWindow) {
        answer(over: window)?.action()
    }

    @MainActor
    func answer(over window: NSWindow?, waiting: Waiting = Waiting()) -> AppAlertButton? {
        var answer: AppAlertButton?
        let panel = AppAlertPanel(self) {
            answer = $0
            waiting.stop()
        }
        // A window takes one sheet at a time and would keep this one waiting.
        let parent = window.flatMap { $0.isVisible && !$0.isMiniaturized && $0.attachedSheet == nil ? $0 : nil }
        panel.appearance = window?.effectiveAppearance
        if let parent { parent.beginSheet(panel) } else { panel.center() }
        waiting.start(panel)
        parent?.endSheet(panel)
        panel.orderOut(nil)
        return answer
    }
}

/// The same card in a panel of its own.
private final class AppAlertPanel: NSPanel {
    convenience init(_ alert: AppAlert, press: @escaping (AppAlertButton) -> Void) {
        let host = NSHostingController(rootView: AppAlertCard(alert: alert, press: press))
        host.safeAreaRegions = []
        self.init(contentViewController: host)
        styleMask = [.titled, .fullSizeContentView]
        title = alert.title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { standardWindowButton($0)?.isHidden = true }
        setContentSize(host.view.fittingSize)
    }
}
