import SwiftUI
import ASTRACore

struct CapabilityMCPServerDraftEditor: View {
    @Binding var draft: CapabilityMCPServerDraft
    let declaredEnvironmentKeys: Set<String>
    var validationMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TextField("Server ID", text: $draft.serverID)
                    .formField(isCode: true)
                TextField("Display name", text: $draft.displayName)
                    .formField()
            }

            FormFieldRow("Transport") {
                FormChoice("Transport", selection: $draft.transport, values: PluginMCPServer.Transport.allCases) {
                    $0.rawValue.uppercased()
                }
            }

            if draft.transport == .stdio {
                TextField("Command", text: $draft.command)
                    .formField(isCode: true)
                labeledEditor("Arguments", text: $draft.argumentsText, minHeight: 64)
            } else {
                TextField("Remote URL", text: $draft.urlText)
                    .formField(isCode: true)
            }

            HStack(alignment: .top, spacing: 10) {
                labeledEditor("Env keys", text: $draft.environmentKeysText, minHeight: 56)
                labeledEditor("Connector bindings", text: $draft.connectorBindingsText, minHeight: 56)
            }

            HStack(alignment: .top, spacing: 10) {
                labeledEditor("Allowed tools", text: $draft.allowedToolsText, minHeight: 68)
                labeledEditor("Excluded tools", text: $draft.excludedToolsText, minHeight: 68)
            }

            HStack(spacing: 12) {
                Toggle("Resources", isOn: $draft.resourcesEnabled)
                Toggle("Prompts", isOn: $draft.promptsEnabled)
                Spacer()
                LabeledMenuField("Trust", selection: $draft.trustLevel, values: Array(PluginMCPServer.TrustLevel.allCases)) {
                    $0.rawValue.capitalized
                }
                .frame(width: 170)
            }
            .formCheckbox()
            .font(Stanford.caption(12))

            HStack(spacing: 6) {
                if declaredEnvironmentKeys.isEmpty {
                    ConfigureCardChip(title: "No declared env keys", color: Stanford.coolGrey)
                } else {
                    ForEach(Array(declaredEnvironmentKeys).sorted(), id: \.self) { key in
                        ConfigureCardChip(title: key, color: ConfigureTab.connectors.color)
                    }
                }
            }

            if let validationMessage {
                Text(validationMessage)
                    .font(Stanford.caption(11))
                    .foregroundStyle(Stanford.cardinalRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func labeledEditor(_ title: String, text: Binding<String>, minHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.textSecondary)
            TextEditor(text: text)
                .frame(minHeight: minHeight)
                .formEditor(isCode: true)
        }
    }
}
