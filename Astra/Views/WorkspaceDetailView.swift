import SwiftUI
import SwiftData
import ASTRAModels
import ASTRAPersistence
import ASTRACore

struct WorkspaceDetailView: View {
    @Bindable var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var newPath = ""
    @State private var sshConnections: [SSHConnection] = []
    @State private var editingSSH: SSHConnection?
    @State private var exportMessage = ""
    @State private var folderRefusal: String?
    @State private var pendingRemoval: PendingRemoval?
    @FocusState private var isWritingInstructions: Bool

    private let iconOptions = [
        "folder.fill", "doc.text.fill", "terminal.fill", "wrench.and.screwdriver.fill",
        "server.rack", "externaldrive.fill", "cpu.fill", "globe",
        "shield.fill", "leaf.fill", "flask.fill", "chart.bar.fill"
    ]

    var body: some View {
        // A workspace can go while its sheet is open, and the sheet runs once more.
        if workspace.isLive { liveBody } else { Color.clear }
    }

    private var pathCount: String {
        let count = workspace.additionalPaths.count
        guard count > 0 else { return "" }
        return "\(count)"
    }

    private var liveBody: some View {
        VStack(spacing: 0) {
            header

            if !exportMessage.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Stanford.paloAltoGreen)
                    Text(exportMessage)
                        .formDetail()
                    Spacer()
                }
                .padding(.horizontal, FormLayout.padding)
                .padding(.bottom, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            Divider()

            FormBody {
                // Identity
                FormGroup("Identity") {
                    FormFieldRow("Name") { FormTextField("Name", text: $workspace.name) }
                }

                // Instructions
                FormGroup("General Instructions") {
                    Text("Describe what this workspace is about. This context is included in every task prompt.")
                        .formDetail()
                        .fixedSize(horizontal: false, vertical: true)
                    instructionsEditor
                        .onChange(of: workspace.instructions) {
                            workspace.updatedAt = Date()
                        }
                }

                WorkspacePackSettingsSection(workspace: workspace)

                // Primary Path
                FormGroup("Working Directory") {
                    HStack {
                        Text(workspace.primaryPath.isEmpty ? "No folder selected" : workspace.primaryPath)
                            .font(Stanford.mono(12))
                            .foregroundStyle(workspace.primaryPath.isEmpty ? Stanford.textTertiary : Stanford.black)
                            .lineLimit(2)
                        Spacer()
                        Button("Browse") { browsePrimaryPath() }
                            .formButton()
                    }
                }

                // Additional Paths
                FormGroup("Additional Paths", detail: pathCount) {
                    Text("Extra source folders, output directories, or related repos.")
                        .formDetail()

                    if !workspace.additionalPaths.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(workspace.additionalPaths.enumerated()), id: \.element) { index, path in
                                if index > 0 {
                                    SubtleDivider()
                                }
                                HStack {
                                    Image(systemName: "folder")
                                        .font(Stanford.ui(12))
                                        .foregroundStyle(Stanford.coolGrey)
                                    Text(path)
                                        .font(Stanford.mono(12))
                                        .lineLimit(1)
                                        .help(path)
                                    Spacer()
                                    Button {
                                        pendingRemoval = PendingRemoval(
                                            title: "Remove Folder?",
                                            message: "“\(path)” will be unlinked from this workspace. The folder itself is not deleted from disk.",
                                            confirmTitle: "Remove Folder",
                                            perform: {
                                                workspace.additionalPaths.removeAll { $0 == path }
                                                workspace.updatedAt = Date()
                                            }
                                        )
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(Stanford.ui(12))
                                            .foregroundStyle(Stanford.coolGrey)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove folder")
                                }
                                .padding(.vertical, 6)
                            }
                        }
                    }

                    Button(workspace.additionalPaths.isEmpty ? "Choose…" : "Add Folder…") { browseAdditionalPath() }
                        .formButton()
                }

                // SSH Connections
                FormGroup("SSH Connections", detail: sshConnections.isEmpty ? "" : sshReachabilitySummary) {
                    Text("Remote folders accessible via SSH for running tasks on remote servers.")
                        .formDetail()

                    if !sshConnections.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(sshConnections.enumerated()), id: \.element.id) { index, conn in
                                if index > 0 {
                                    SubtleDivider()
                                }
                                sshRow(conn)
                            }
                        }
                    }

                    Button(sshConnections.isEmpty ? "Connect…" : "Add SSH Connection…") {
                        editingSSH = SSHConnection()
                    }
                    .formButton()
                }

                // Skills
                FormGroup("Skills") {
                    Text("\(listedSkills.count)")
                        .formDetail()
                } content: {
                    if listedSkills.isEmpty {
                        Text("No skills configured. Open Skills Manager to add some.")
                            .formDetail()
                    } else {
                        FlowLayout(spacing: 6) {
                            ForEach(listedSkills) { skill in
                                Label(skill.name, systemImage: skill.icon)
                                    .formDetail()
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.primary.opacity(Stanford.fillSoft))
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }

                // Stats
                FormGroup("Stats") {
                    VStack(spacing: 0) {
                        statRow("Tasks", value: "\(workspace.tasks.count)")
                        SubtleDivider()
                        statRow("Tokens", value: Formatters.formatTokens(workspace.totalTokens))
                        SubtleDivider()
                        statRow("Cost", value: String(format: "$%.2f", workspace.totalCost))
                    }
                }
            }

            Divider()
            FormFooter {
                Button("Done") { dismiss() }
                    .formButton(.primary)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: FormLayout.width, height: 700)
        .formBackground()
        .workspaceFolderRefusalAlert($folderRefusal)
        .appAlert(item: $pendingRemoval) { removal in
            AppAlert(removal.title, removal.message) {
                AppAlertButton(removal.confirmTitle, role: .destructive) { removal.perform() }
                AppAlertButton.cancel
            }
        }
        // By the connection: with a flag beside it, the first one opened an empty
        // sheet that could not be closed.
        .sheet(item: $editingSSH) { conn in
            SSHConnectionEditorView(
                connection: conn,
                onSave: { updated in
                    if let idx = sshConnections.firstIndex(where: { $0.id == updated.id }) {
                        sshConnections[idx] = updated
                    } else {
                        sshConnections.append(updated)
                    }
                    saveSSHConnections()
                    editingSSH = nil
                },
                onCancel: { editingSSH = nil }
            )
        }
        .onAppear {
            sshConnections = SSHConnectionManager.load(workspacePath: workspace.primaryPath)
        }
        .onChange(of: workspace.primaryPath) {
            sshConnections = SSHConnectionManager.load(workspacePath: workspace.primaryPath)
        }
        .onDisappear {
            WorkspacePersistenceCoordinator.flushPendingExport(workspace: workspace, modelContext: modelContext)
        }
    }

    @ViewBuilder
    private var header: some View {
        HStack(alignment: .top) {
            FormTitle(title: "Workspace Settings", detail: workspace.name)
            Spacer()
            exportMenu.menuFieldStyle().fixedSize()
        }
        .padding(FormLayout.padding)
        .padding(.bottom, -6)
    }

    private var exportMenu: some View {
        AppMenu(name: "Export") {
            Button("Export Config...") { exportConfig() }
            Button("Export to Workspace Folder") { autoExportConfig() }
            Button("Export Portable Package...") { exportPortablePackage() }
        } label: {
            FormMenuLabel("Export")
        }
    }

    @ViewBuilder
    private var instructionsEditor: some View {
        let editor = TextEditor(text: $workspace.instructions)
            .font(Stanford.body(14))
            .frame(minHeight: 60, maxHeight: 120)
            .scrollContentBackground(.hidden)
        editor
            .focused($isWritingInstructions)
            .accessibilityLabel("General Instructions")
            .formEditorBox(isFocused: isWritingInstructions)
    }

    /// The workspace's own skill rows, without the universal skills and the
    /// rows restored under their names.
    private var listedSkills: [Skill] {
        WorkspaceCapabilities.listedSkillRows(of: workspace).sorted { $0.name < $1.name }
    }

    /// Shared reachability carried in the section heading instead of a status
    /// glyph on every row (group status, don't repeat).
    private var sshReachabilitySummary: String {
        let reachable = sshConnections.filter { $0.lastTestResult == true }.count
        if reachable == sshConnections.count {
            return "· \(sshConnections.count)"
        }
        return "· \(reachable)/\(sshConnections.count) reachable"
    }

    /// Collapsed SSH summary row: quiet leading icon, strong title, one-line
    /// target subtitle, and a single remove verb. The whole row body opens the
    /// editor sheet (the expanded edit surface); only an exceptional failing
    /// connection shows a quiet status glyph.
    private func sshRow(_ conn: SSHConnection) -> some View {
        HStack(spacing: 8) {
            Button {
                editingSSH = conn
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "network")
                        .font(Stanford.ui(12))
                        .foregroundStyle(Stanford.textSecondary)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(conn.displayLabel)
                            .font(Stanford.ui(13, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("\(conn.sshTarget):\(conn.remotePath)")
                            .font(Stanford.ui(12, design: .monospaced))
                            .foregroundStyle(Stanford.textSecondary)
                            .lineLimit(1)
                    }
                    .help("\(conn.sshTarget):\(conn.remotePath)")

                    Spacer()

                    // Exceptional state only: a failing connection gets a quiet
                    // glyph; reachable/untested connections rely on the heading.
                    if conn.lastTestResult == false {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(Stanford.ui(12))
                            .foregroundStyle(Stanford.statusWarn)
                            .help("Last connection test failed")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                pendingRemoval = PendingRemoval(
                    title: "Remove SSH Connection?",
                    message: "“\(conn.displayLabel)” (\(conn.sshTarget):\(conn.remotePath)) will be removed from this workspace. The remote server and its files are not affected.",
                    confirmTitle: "Remove Connection",
                    perform: {
                        sshConnections.removeAll { $0.id == conn.id }
                        saveSSHConnections()
                    }
                )
            } label: {
                Image(systemName: "trash")
                    .font(Stanford.ui(12))
                    .foregroundStyle(Stanford.coolGrey)
            }
            .buttonStyle(.plain)
            .help("Remove connection")
        }
        .padding(.vertical, 6)
    }

    /// Quiet key-value row for read-only facts (state reads as rows; verbs read
    /// as buttons in the footer).
    private func statRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
            Spacer()
            Text(value)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(Stanford.black)
        }
        .padding(.vertical, 6)
    }

    private func saveSSHConnections() {
        SSHConnectionManager.save(sshConnections, workspacePath: workspace.primaryPath)
        WorkspacePersistenceCoordinator.scheduleAutoExport(workspace: workspace, modelContext: modelContext)
    }

    private func browsePrimaryPath() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = "Select or create the main working directory"
        if panel.runModal() == .OK, let url = panel.url {
            let outcome = WorkspaceConfiguredRoots.setPrimaryPath(url.path, on: workspace)
            folderRefusal = outcome.refusalMessage
            guard folderRefusal == nil else { return }
            sshConnections = SSHConnectionManager.load(workspacePath: url.path)
            workspace.updatedAt = Date()
            WorkspacePersistenceCoordinator.scheduleAutoExport(workspace: workspace, modelContext: modelContext)
        }
    }

    private func browseAdditionalPath() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.message = "Select or create additional source folders"
        if panel.runModal() == .OK {
            let outcome = WorkspaceConfiguredRoots.addAdditionalPaths(panel.urls.map(\.path), to: workspace)
            folderRefusal = outcome.refusalMessage
            guard folderRefusal == nil else { return }
            workspace.updatedAt = Date()
            WorkspacePersistenceCoordinator.scheduleAutoExport(workspace: workspace, modelContext: modelContext)
        }
    }

    private func exportConfig() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(workspace.name.replacingOccurrences(of: " ", with: "-").lowercased())-workspace.json"
        panel.allowedContentTypes = [.json]
        panel.message = "Export workspace config"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try WorkspaceConfigManager.exportToFile(workspace: workspace, modelContext: modelContext, url: url)
                withAnimation { exportMessage = "Exported to \(url.lastPathComponent)" }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    withAnimation { exportMessage = "" }
                }
            } catch {
                exportMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    private func autoExportConfig() {
        WorkspacePersistenceCoordinator.flushPendingExport(workspace: workspace, modelContext: modelContext)
        withAnimation {
            exportMessage = "Saved to \(workspace.displayPath)/\(WorkspaceFileLayout.supportDirectoryName)/\(WorkspaceFileLayout.workspaceConfigFileName)"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            withAnimation { exportMessage = "" }
        }
    }

    // Unlike Export Config's NSSavePanel (which picks an existing file type,
    // .json), this package is a directory bundle the exporter creates fresh —
    // no allowedContentTypes restriction, the panel just needs a destination
    // path that doesn't exist yet.
    private func exportPortablePackage() {
        let panel = NSSavePanel()
        let slug = workspace.name.replacingOccurrences(of: " ", with: "-").lowercased()
        panel.nameFieldStringValue = "\(slug).astra-share"
        panel.message = "Export a portable workspace package"
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let chosenURL = panel.url else { return }
        // The import route only recognizes a package by its `.astra-share`
        // extension. If the user edited the save-panel name and dropped or
        // changed it, re-append it so the app's own export can still re-enter
        // the package review flow instead of falling through to the legacy
        // folder importer.
        let normalizedExtension = chosenURL.pathExtension != "astra-share"
        let url = normalizedExtension
            ? chosenURL.deletingPathExtension().appendingPathExtension("astra-share")
            : chosenURL
        let fm = FileManager.default
        do {
            // Only when the user picked an existing `.astra-share` in the panel
            // (so NSSavePanel's Replace prompt named exactly this file) do we
            // replace it. If we NORMALIZED the extension and that path happens to
            // already exist, the panel never asked to replace it — don't clobber.
            if fm.fileExists(atPath: url.path), normalizedExtension {
                exportMessage = "A package named \(url.lastPathComponent) already exists. Choose that name to replace it."
                return
            }
            // Export to a private temp path FIRST, then atomically swap into place
            // on success — so a projection/disk/validation error never destroys
            // the user's previous export.
            let tempURL = url.deletingLastPathComponent()
                .appendingPathComponent(".astra-share-export-\(UUID().uuidString).tmp", isDirectory: true)
            defer { try? fm.removeItem(at: tempURL) }
            let result = try WorkspacePackageExporter().exportConfigurationPackage(
                workspace: workspace,
                modelContext: modelContext,
                to: tempURL
            )
            if fm.fileExists(atPath: url.path) {
                // Atomic exchange — never leave a window where neither the old nor
                // the new export exists (a remove-then-move loses the prior export
                // if the move fails).
                _ = try fm.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: url)
            }
            withAnimation {
                exportMessage = "Exported \(result.manifest.appEntries.count) app(s), " +
                    "\(result.manifest.capabilityEntries.count) capability(ies) to \(url.lastPathComponent)"
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                withAnimation { exportMessage = "" }
            }
        } catch {
            exportMessage = "Export failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Pending Removal

/// Stages a destructive removal so the confirmation dialog can name exactly what
/// will be removed and run the removal only on an explicit second tap.
private struct PendingRemoval: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    let perform: () -> Void
}

// MARK: - SSH Connection Editor

struct SSHConnectionEditorView: View {
    @State var connection: SSHConnection
    let onSave: (SSHConnection) -> Void
    let onCancel: () -> Void

    @State private var selectedTab = "form"
    @State private var isTesting = false
    @State private var testMessage = ""
    @State private var testSuccess: Bool?
    @State private var rawConfigText = ""
    @State private var configHosts: [SSHConnectionManager.SSHConfigHost] = []
    @State private var configFilePath = "~/.ssh/config"
    @FocusState private var isWritingConfig: Bool
    @FocusState private var isWritingPort: Bool

    var isValid: Bool {
        !connection.host.trimmingCharacters(in: .whitespaces).isEmpty &&
        !connection.user.trimmingCharacters(in: .whitespaces).isEmpty &&
        !connection.hasOptionAsDestination
    }

    var body: some View {
        VStack(spacing: 0) {
            FormTitle(title: "SSH Connection")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], FormLayout.padding)
                .padding(.bottom, 8)

            // Mode picker
            FormChoice("Mode", selection: $selectedTab, values: ["form", "text", "import"], name: Self.tabName)
                .labelsHidden()
                .padding(.horizontal, sidePadding)
                .padding(.vertical, 8)
                .padding(.bottom, 8)

            Divider()

            switch selectedTab {
            case "form":
                formTab
            case "text":
                textEditTab
            case "import":
                importTab
            default:
                EmptyView()
            }

            Divider()

            // Test + Save footer
            HStack {
                Button {
                    testConnection()
                } label: {
                    HStack(spacing: 6) {
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        }
                        Text(isTesting ? "Testing..." : "Test")
                    }
                }
                .formButton()
                .disabled(!isValid || isTesting)

                if let success = testSuccess {
                    HStack(spacing: 4) {
                        Image(systemName: success ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(success ? Stanford.paloAltoGreen : Stanford.cardinalRed)
                        Text(success ? "OK" : "Failed")
                            .font(Stanford.caption(12))
                            .foregroundStyle(success ? Stanford.paloAltoGreen : Stanford.cardinalRed)
                    }
                }

                if !testMessage.isEmpty {
                    Text(testMessage)
                        .formDetail()
                        .lineLimit(1)
                }

                Spacer()

                Button("Cancel") { onCancel() }
                    .formButton()

                Button("Save") {
                    onSave(connection)
                }
                .formButton(.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
            .padding(.horizontal, sidePadding)
            .padding(.vertical)
        }
        .frame(width: 560, height: 600)
        .formBackground()
        .onAppear {
            rawConfigText = connectionToConfigText(connection)
        }
    }

    private var sidePadding: CGFloat? { FormLayout.padding }

    private static func tabName(_ tab: String) -> String {
        switch tab {
        case "form": "Form"
        case "text": "Text Edit"
        default: "Import from Config"
        }
    }

    // MARK: - Form Tab

    private var formTab: some View {
        appFormTab
    }

    private var appFormTab: some View {
        FormBody {
            FormGroup("Connection") {
                FormFieldRow("Name") { FormTextField("Name", prompt: "e.g., dev-server", text: $connection.name) }
                FormFieldRow("Host") { FormTextField("Host", prompt: "hostname or IP", text: $connection.host) }
                FormFieldRow("User") { FormTextField("User", prompt: "SSH username", text: $connection.user) }
                FormFieldRow("Port") {
                    TextField("Port", value: $connection.port, format: .number)
                        .textFieldStyle(.plain)
                        .font(Stanford.ui(13))
                        .focused($isWritingPort)
                        .accessibilityLabel("Port")
                        .modifier(CapabilityFieldBox(isFocused: isWritingPort))
                        .frame(width: 90)
                }
            }
            FormGroup("Remote Path") {
                FormFieldRow("Path") {
                    FormTextField("Path", prompt: "e.g., ~/projects/myapp", text: $connection.remotePath)
                }
            }
            FormGroup("Authentication") {
                FormFieldRow("Key File") {
                    FormTextField("Key File", prompt: "Default (~/.ssh/id_rsa)", text: $connection.keyPath)
                    Button("Browse") { browseKeyFile() }
                        .formButton()
                }
                Text("Leave empty to use default SSH key.")
                    .formDetail()
            }
            if !connection.configAlias.isEmpty {
                FormGroup("SSH Config") { configAliasNote }
            }
        }
    }

    @ViewBuilder
    private var configAliasNote: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(Stanford.paloAltoGreen)
            Text("Uses SSH config alias: **\(connection.configAlias)**")
                .font(Stanford.body(14))
            Spacer()
        }
        Text("Connection will use your ~/.ssh/config settings including ProxyCommand.")
            .formDetail()
    }

    // MARK: - Text Edit Tab

    private var textEditTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Paste or edit SSH config block directly:")
                .formDetail()
                .padding(.horizontal, sidePadding)
                .padding(.top, 16)

            configEditor
                .padding(.horizontal, sidePadding)

            HStack {
                Button("Apply") {
                    applyConfigText()
                }
                .formButton()
                .disabled(rawConfigText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if isValid {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Stanford.paloAltoGreen)
                        Text("Parsed: \(connection.sshTarget)")
                            .formDetail()
                    }
                }

                Spacer()
            }
            .padding(.horizontal, sidePadding)
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private var configEditor: some View {
        let editor = TextEditor(text: $rawConfigText)
            .font(Stanford.ui(12, design: .monospaced))
            .scrollContentBackground(.hidden)
        editor
            .focused($isWritingConfig)
            .accessibilityLabel("SSH config")
            .formEditorBox(isFocused: isWritingConfig)
    }

    // MARK: - Import Tab

    private var importTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                FormTextField(
                    "Config file", text: $configFilePath, isCode: true
                )
                Button("Browse") { browseConfigFile() }
                    .formButton()
                Button("Load") { loadConfigFile() }
                    .formButton()
            }
            .padding(.horizontal, sidePadding)
            .padding(.top, 16)

            if configHosts.isEmpty {
                VStack {
                    Spacer()
                    Text("Click Load to read hosts from your SSH config file.")
                        .formDetail()
                        .frame(maxWidth: .infinity)
                    Spacer()
                }
            } else {
                ScrollView {
                    WorkspacePageCard {
                        ForEach(configHosts) { host in
                            if host.id != configHosts.first?.id { Divider() }
                            configHostRow(host).padding(.vertical, 9)
                        }
                    }
                    .padding(.horizontal, FormLayout.padding)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    private func configHostRow(_ host: SSHConnectionManager.SSHConfigHost) -> some View {
        Button {
            selectConfigHost(host)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name)
                        .font(Stanford.body(14))
                        .fontWeight(.medium)
                        .foregroundStyle(Stanford.black)
                    Text("\(host.user.isEmpty ? "?" : host.user)@\(host.hostname)")
                        .font(Stanford.ui(12, design: .monospaced))
                        .foregroundStyle(Stanford.textSecondary)
                }
                Spacer()
                if !host.identityFile.isEmpty {
                    Image(systemName: "key")
                        .font(Stanford.ui(11))
                        .foregroundStyle(Stanford.coolGrey)
                }
                Image(systemName: "arrow.right.circle")
                    .foregroundStyle(Stanford.workspaceAccent)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private func testConnection() {
        isTesting = true
        testMessage = ""
        testSuccess = nil

        let conn = connection
        Task {
            let result = await SSHConnectionManager.test(conn)
            await MainActor.run {
                isTesting = false
                testSuccess = result.success
                testMessage = result.message
                connection.lastTestedAt = Date()
                connection.lastTestResult = result.success
            }
        }
    }

    private func browseKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        panel.message = "Select SSH private key"
        if panel.runModal() == .OK, let url = panel.url {
            connection.keyPath = url.path
        }
    }

    private func browseConfigFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        panel.message = "Select SSH config file"
        if panel.runModal() == .OK, let url = panel.url {
            configFilePath = url.path
            loadConfigFile()
        }
    }

    private func loadConfigFile() {
        configHosts = SSHConnectionManager.parseSSHConfig(at: configFilePath)
    }

    private func selectConfigHost(_ host: SSHConnectionManager.SSHConfigHost) {
        connection = SSHConnectionManager.connectionFromConfig(host, remotePath: connection.remotePath)
        rawConfigText = connectionToConfigText(connection)
        selectedTab = "form"
    }

    private func connectionToConfigText(_ conn: SSHConnection) -> String {
        var lines: [String] = []
        lines.append("Host \(conn.name.isEmpty ? "my-server" : conn.name)")
        if !conn.host.isEmpty { lines.append("  Hostname \(conn.host)") }
        if !conn.user.isEmpty { lines.append("  User \(conn.user)") }
        if conn.port != 22 { lines.append("  Port \(conn.port)") }
        if !conn.keyPath.isEmpty { lines.append("  IdentityFile \(conn.keyPath)") }
        return lines.joined(separator: "\n")
    }

    private func applyConfigText() {
        let hosts = SSHConnectionManager.parseSSHConfig(from: rawConfigText)
        guard let first = hosts.first else { return }
        let remotePath = connection.remotePath
        connection = SSHConnectionManager.connectionFromConfig(first, remotePath: remotePath)
    }
}
