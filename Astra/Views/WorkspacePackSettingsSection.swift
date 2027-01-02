import SwiftUI
import SwiftData
import ASTRAModels
import ASTRAPersistence

struct WorkspacePackSettingsSection: View {
    @Bindable var workspace: Workspace
    @Environment(\.modelContext) private var modelContext
    @State private var snapshot = AstraPackCatalogSnapshot(entries: [], diagnostics: [])
    @State private var hasLoadedPacks = false

    private var presentation: WorkspacePackSettingsPresentation {
        WorkspacePackSettingsPresentation.make(
            snapshot: snapshot,
            enabledPackIDs: workspace.enabledPackIDs
        )
    }

    var body: some View {
        FormGroup(
            "Packs", detail: hasLoadedPacks ? "\(presentation.enabledCount)/\(presentation.availableCount)" : ""
        ) {
            Button {
                reloadPacks()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .formButton(.verb)
            .help("Reload packs")
        } content: {
            if presentation.rows.isEmpty {
                Text("No packs available.")
                    .formDetail()
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(presentation.rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            SubtleDivider()
                        }
                        WorkspacePackSettingsRow(
                            row: row,
                            isEnabled: Binding(
                                get: { isPackEnabled(row.id) },
                                set: { setPack(row.id, enabled: $0) }
                            )
                        )
                        .padding(.vertical, 8)
                    }
                }
            }

            if !presentation.diagnostics.isEmpty {
                SubtleDivider()
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(presentation.diagnostics) { diagnostic in
                        WorkspacePackDiagnosticRow(diagnostic: diagnostic)
                    }
                }
            }
        }
        .task {
            if !hasLoadedPacks {
                reloadPacks()
            }
        }
    }

    private func isPackEnabled(_ packID: String) -> Bool {
        Set(WorkspacePackSelectionPolicy.normalized(workspace.enabledPackIDs)).contains(packID)
    }

    private func setPack(_ packID: String, enabled: Bool) {
        let nextPackIDs = WorkspacePackSelectionPolicy.enabledPackIDs(
            current: workspace.enabledPackIDs,
            setting: packID,
            isEnabled: enabled
        )
        guard workspace.enabledPackIDs != nextPackIDs else { return }
        WorkspaceCapabilityActivation.mutate(workspace) { $0.packIDs = nextPackIDs }
        workspace.updatedAt = Date()
        WorkspacePersistenceCoordinator.scheduleAutoExport(workspace: workspace, modelContext: modelContext)
    }

    private func reloadPacks() {
        snapshot = AstraPackCatalog().load()
        hasLoadedPacks = true
    }
}

private struct WorkspacePackSettingsRow: View {
    var row: WorkspacePackSettingsPresentation.Row
    @Binding var isEnabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: row.iconSystemName)
                    .font(Stanford.ui(15))
                    .foregroundStyle(iconColor)
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name)
                        .font(Stanford.body(14).weight(.semibold))
                        .foregroundStyle(Stanford.black)
                    Text(metadataText)
                        .formDetail()
                    if !row.description.isEmpty {
                        Text(row.description)
                            .formDetail()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 12)

                Toggle("Enable \(row.name)", isOn: $isEnabled)
                    .labelsHidden()
                    .formSwitch()
            }

            VStack(alignment: .leading, spacing: 4) {
                WorkspacePackFactRow(label: "Shelves", value: row.shelfSummary)
                WorkspacePackFactRow(label: "Templates", value: row.templateSummary)
                WorkspacePackFactRow(label: "Capabilities", value: row.capabilitySummary)
                WorkspacePackFactRow(label: "Policies", value: row.policySummary)
            }
            .padding(.leading, 30)
        }
    }

    private var metadataText: String {
        [row.sourceLabel, row.versionLabel]
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
    }

    private var iconColor: Color {
        row.sourceLabel == "Missing" ? Stanford.cardinalRed : Stanford.coolGrey
    }
}

private struct WorkspacePackFactRow: View {
    var label: String
    var value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).formDetail()
                .frame(width: 78, alignment: .leading)
            Text(value)
                .formDetail()
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }
}

private struct WorkspacePackDiagnosticRow: View {
    var diagnostic: WorkspacePackSettingsPresentation.Diagnostic

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Stanford.ui(12))
                .foregroundStyle(Stanford.cardinalRed)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(diagnostic.title)
                    .font(Stanford.caption(12).weight(.semibold))
                    .foregroundStyle(Stanford.black)
                Text(diagnostic.detail)
                    .formDetail()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
