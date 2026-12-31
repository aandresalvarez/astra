import AppKit
import SwiftUI

/// Back, forward, reload, the address and "…" of a page in the shelf.
struct WorkspacePageToolbar: View {
    @ObservedObject var page: ShelfBrowserSession
    /// Whether the person just opened this page. It also comes back with its
    /// workspace, and must not take the caret from the composer then.
    let takesFocus: () -> Bool
    /// The keyboard goes to the page.
    let focusPage: () -> Void

    @State private var text = ""
    @State private var edit = ShelfBrowserAddressEditModel(display: WorkspacePageAddress.text(for:))
    @FocusState private var isAddressFocused: Bool

    /// With the line under it, 45 points.
    static let height: CGFloat = 44

    /// Without "about:blank", which is no address for a person.
    private var address: String { page.hasDisplayablePage ? page.currentURL : "" }

    var body: some View {
        HStack(spacing: 4) {
            ShelfBrowserToolbarButton(
                systemImage: "chevron.left", help: page.canGoBack ? "Back" : "No previous page",
                isDisabled: !page.canGoBack, action: page.goBack
            )
            ShelfBrowserToolbarButton(
                systemImage: "chevron.right", help: page.canGoForward ? "Forward" : "No next page",
                isDisabled: !page.canGoForward, action: page.goForward
            )
            ShelfBrowserReloadButton(session: page)
            addressField
            WorkspacePageMenu(page: page)
        }
        .padding(.horizontal, 10)
        .frame(height: Self.height)
        .background { keys }
        .onAppear { edit.navigationCommitted(text: &text, currentURL: address) }
        .task {
            guard takesFocus() else { return }
            // The field is not in the window yet when the page appears.
            try? await Task.sleep(for: .milliseconds(80))
            if !Task.isCancelled { isAddressFocused = true }
        }
        .onChange(of: address) { _, address in
            if !isAddressFocused { edit.navigationCommitted(text: &text, currentURL: address) }
        }
        .onChange(of: isAddressFocused) { _, isFocused in
            guard isFocused else { return edit.focusLost(text: &text, currentURL: address) }
            edit.focusGained(text: &text, currentURL: address)
            selectAddress()
        }
    }

    private var addressField: some View {
        TextField("Address", text: $text, prompt: Text("Enter a URL"))
            .textFieldStyle(.plain)
            .labelsHidden()
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.black)
            .focused($isAddressFocused)
            .onSubmit(load)
            .onExitCommand(perform: revert)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(
                Color.primary.opacity(Stanford.fillSoft),
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .overlay {
                if isAddressFocused {
                    RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                        .strokeBorder(Stanford.interactive, lineWidth: Stanford.strokeFocusWidth)
                }
            }
            .help(address.isEmpty ? "Enter a URL" : WorkspacePageAddress.help(for: address))
            .accessibilityLabel("Address")
    }

    /// They work while the page is on screen, because the view is there only then.
    private var keys: some View {
        ZStack {
            Button("Edit the address") {
                isAddressFocused = true
                selectAddress()
            }
            .keyboardShortcut("l", modifiers: .command)
            Button("Reload") { page.reload() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!page.hasDisplayablePage)
        }
        .buttonStyle(.plain)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func load() {
        let target = edit.submissionTarget(
            text: text, currentURL: address, isFocused: isAddressFocused, hasDisplayablePage: page.hasDisplayablePage
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !page.controlledBrowser.isLaunching else { return }
        page.load(target, source: "address_bar")
        isAddressFocused = false
    }

    private func revert() {
        edit.reverted(text: &text, currentURL: address)
        // In an empty page there is nothing else to go to.
        guard page.hasDisplayablePage else { return }
        isAddressFocused = false
        // The controlled browser would come to the front with its window.
        if !page.isUsingControlledBrowser { focusPage() }
    }

    /// The whole address is in the field a moment after the focus.
    private func selectAddress() {
        Task {
            try? await Task.sleep(for: .milliseconds(30))
            if isAddressFocused { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
        }
    }
}

/// What a page can do besides its toolbar.
private struct WorkspacePageMenu: View {
    @ObservedObject var page: ShelfBrowserSession

    var body: some View {
        Menu {
            ShelfBrowserOpenOutsideButton(session: page)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(page.currentURL, forType: .string)
            } label: {
                Label("Copy address", systemImage: "doc.on.doc")
            }
            .disabled(!page.hasDisplayablePage)
            Divider()
            ShelfBrowserEnginePicker(session: page).pickerStyle(.inline)
            Text(TaskPageWords.engine(page.engine))
            if let issue = page.agentControlPermissionIssue {
                Section(issue.title) {
                    Button {
                        page.openAgentControlPrivacySettings()
                    } label: {
                        Label(issue.actionTitle, systemImage: "gearshape")
                    }
                    Button("Check again") {
                        page.enqueueOwnedOperation { await page.checkAgentControlPermissionAgain() }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(ShelfToolbarButtonStyle())
        .fixedSize()
        .help("Browser options")
        .accessibilityLabel("Browser options")
    }
}
