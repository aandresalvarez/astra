import SwiftUI
import SwiftData
import ASTRAModels
import ASTRAPersistence

// MARK: - Local Tool Editor

struct LocalToolEditorView: View {
    @Bindable var tool: LocalTool
    var workspace: Workspace? = nil
    let onDelete: () -> Void
    var onDuplicate: ((LocalTool) -> Void)? = nil
    @Environment(\.modelContext) private var modelContext
    @FocusState private var isNameFocused: Bool
    @State private var pendingToolDeletion: PendingToolDeletion?

    private let typeOptions = [
        ("cli", "CLI Command", "terminal"),
        ("script", "Script File", "doc.text.fill"),
        ("mcp", "MCP Tool", "puzzlepiece.extension"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FormLayout.groupSpacing) {
                // Identity
                FormGroup("Identity") {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("Name", text: $tool.name)
                            .formField()
                            .focused($isNameFocused)
                        TextField("Description", text: $tool.toolDescription)
                            .formField()

                        // Type picker
                        FormFieldRow("Type") {
                            FormChoice("Type", selection: typeSelection, values: typeOptions.map(\.0)) { type in
                                typeOptions.first { $0.0 == type }?.1 ?? type
                            }
                        }
                    }
                }

                // Command
                FormGroup("Command") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(commandHint)
                            .formDetail()

                        TextField(commandPlaceholder, text: $tool.command)
                            .formField(isCode: true)

                        if tool.toolType != "mcp" {
                            TextField("Default arguments (optional)", text: $tool.arguments)
                                .formField(isCode: true)
                        }

                        // Browse button for scripts
                        if tool.toolType == "script" {
                            Button {
                                browseScript()
                            } label: {
                                Label("Browse...", systemImage: "folder")
                            }
                            .formButton()
                        }
                    }
                }

                // Preview
                if !tool.command.isEmpty {
                    FormGroup("Preview") {
                        HStack {
                            Image(systemName: "terminal")
                                .font(Stanford.ui(13))
                                .foregroundStyle(Stanford.coolGrey)
                            Text(tool.displayCommand)
                                .font(Stanford.ui(13, design: .monospaced))
                                .foregroundStyle(Stanford.black)
                            Spacer()
                        }
                    }
                }

                // Sharing
                if workspace != nil || tool.isGlobal {
                    FormGroup("Sharing") {
                        if tool.isGlobal {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle(isOn: Binding(
                                    get: {
                                        guard let workspace else { return false }
                                        return workspace.enabledGlobalToolIDs.contains(tool.id.uuidString)
                                    },
                                    set: { enabled in
                                        guard let workspace else { return }
                                        if enabled {
                                            CapabilitySharing.enableShared(tool, in: workspace)
                                        } else {
                                            CapabilitySharing.disableShared(tool, in: workspace)
                                        }
                                        saveSharingChange()
                                    }
                                )) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Enabled in this workspace")
                                            .font(Stanford.body(14))
                                        Text("The shared tool stays installed for other workspaces.")
                                            .font(Stanford.caption(12))
                                            .foregroundStyle(Stanford.textSecondary)
                                    }
                                }
                                .formCheckbox()
                                .disabled(workspace == nil)

                                Button {
                                    duplicateForWorkspace()
                                } label: {
                                    Label("Duplicate for this workspace", systemImage: "doc.on.doc")
                                }
                                .formButton()
                                .disabled(workspace == nil)
                            }
                        } else {
                            Toggle(isOn: Binding(
                                get: { tool.isGlobal },
                                set: { newValue in
                                    if newValue {
                                        CapabilitySharing.promoteToShared(tool, in: workspace)
                                    }
                                    saveSharingChange()
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Shared across all workspaces")
                                        .font(Stanford.body(14))
                                    Text("Enable this tool in any workspace's plug-ins panel")
                                        .font(Stanford.caption(12))
                                        .foregroundStyle(Stanford.textSecondary)
                                }
                            }
                            .formCheckbox()
                        }
                    }
                }

                // Delete
                HStack {
                    Spacer()
                    Button(role: .destructive) {
                        let name = tool.name.isEmpty ? "Untitled" : tool.name
                        pendingToolDeletion = PendingToolDeletion(name: name, perform: onDelete)
                    } label: {
                        Label("Delete Tool", systemImage: "trash")
                    }
                    .formButton(.destructive)
                }
            }
            .padding()
        }
        .appAlert(item: $pendingToolDeletion) { deletion in
            AppAlert("Delete Tool", "Delete \u{201C}\(deletion.name)\u{201D}? This can't be undone.") {
                AppAlertButton("Delete", role: .destructive) { deletion.perform() }
                AppAlertButton.cancel
            }
        }
        .onAppear { if tool.name == "New Tool" { isNameFocused = true } }
        .onDisappear {
            tool.updatedAt = Date()
            WorkspacePersistenceCoordinator.flushPendingExport(workspace: workspace ?? tool.workspace, modelContext: modelContext)
        }
    }

    private var typeSelection: Binding<String> {
        Binding(get: { tool.toolType }, set: { type in
            tool.toolType = type
            tool.icon = typeOptions.first { $0.0 == type }?.2 ?? tool.icon
            tool.updatedAt = Date()
        })
    }

    private var commandHint: String {
        switch tool.toolType {
        case "script": return "Path to a script file (.sh, .py, .rb, .js)"
        case "mcp": return "MCP tool name (e.g. mcp__server__tool_name)"
        case "cli": return "CLI command to execute (e.g. jq, curl, docker)"
        default: return "Command or path"
        }
    }

    private var commandPlaceholder: String {
        switch tool.toolType {
        case "script": return "/path/to/script.sh"
        case "mcp": return "mcp__server__tool"
        case "cli": return "command"
        default: return "command"
        }
    }

    private func browseScript() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.message = "Select a script file"
        if panel.runModal() == .OK, let url = panel.url {
            tool.command = url.path
            tool.updatedAt = Date()
        }
    }

    private func duplicateForWorkspace() {
        guard let workspace else { return }
        let copy = CapabilitySharing.duplicateForWorkspace(tool, in: workspace)
        modelContext.insert(copy)
        onDuplicate?(copy)
        saveSharingChange()
    }

    private func saveSharingChange() {
        CapabilityPersistence.saveResourceMutation(
            workspace: workspace ?? tool.workspace,
            isGlobal: tool.isGlobal,
            modelContext: modelContext
        )
        AppLogger.audit(.localToolUpdated, category: "UI", fields: [
            "tool_id": tool.id.uuidString,
            "is_global": String(tool.isGlobal)
        ])
    }
}

private struct PendingToolDeletion: Identifiable {
    let id = UUID()
    let name: String
    let perform: () -> Void
}
