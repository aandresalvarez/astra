import SwiftUI

/// What a file brings, before anything of it is added: the page of a capability
/// with "Add to ASTRA".
struct CapabilityFilePage: View {
    let state: CapabilityPagesState
    let file: CapabilityFilePreview
    let actions: CapabilityPageActions

    var body: some View {
        CapabilityPageScroll { isWide in
            title
            HStack(alignment: .top, spacing: 36) {
                VStack(alignment: .leading, spacing: 28) { main }.frame(maxWidth: .infinity, alignment: .leading)
                if isWide { CapabilitySideFacts(facts: file.facts).frame(width: 180, alignment: .leading) }
            }
            if !isWide { CapabilityFactsCard(facts: file.facts) }
        }
    }

    private var isAdding: Bool { state.addedFile == file.id }

    private var title: some View {
        CapabilityPageTitle(
            mark: CapabilityMark(
                capabilityID: file.package?.id ?? "", name: file.package == nil ? "" : file.name, symbolName: file.package?.icon ?? ""
            ),
            size: 60, title: file.name, detail: file.detail
        ) {
            CapabilityQuietButton("Cancel") { state.cancelFile() }
            CapabilityPrimaryButton(CapabilityFileWords.add, isBusy: isAdding) { actions.addFile(file) }
                .disabled(!file.canAdd || isAdding)
                .keyboardShortcut(.return, modifiers: .command)
        }
    }

    @ViewBuilder
    private var main: some View {
        if !file.blockers.isEmpty {
            CapabilityFileNotices(
                title: CapabilityFileWords.blockersTitle, notices: file.blockers,
                symbolName: "exclamationmark.triangle", color: Stanford.statusError
            )
        }
        if !file.warnings.isEmpty {
            CapabilityFileNotices(
                title: CapabilityFileWords.warningsTitle, notices: file.warnings,
                symbolName: "info.circle", color: Stanford.statusWarn
            )
        }
        if !file.readings.isEmpty {
            CapabilityPart("What tasks should know", detail: CapabilityFileWords.textDetail) {
                ForEach(file.readings) { reading in
                    if reading.id != file.readings.first?.id { Divider() }
                    VStack(alignment: .leading, spacing: 6) {
                        if let title = reading.title {
                            Text(title)
                                .font(Stanford.ui(13, weight: .semibold))
                                .foregroundStyle(Stanford.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
                        }
                        CapabilityInstructionsText(text: reading.text)
                    }
                    .padding(.vertical, 14)
                }
            }
        }
        if !file.uses.isEmpty {
            CapabilityPart(CapabilityFileWords.usesTitle, detail: CapabilityFileWords.usesDetail) {
                ForEach(file.uses) { use in
                    CapabilityFormRow(use.title, isFirst: use.id == file.uses.first?.id) {
                        Text(use.detail)
                            .font(Stanford.ui(14))
                            .foregroundStyle(Stanford.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

private struct CapabilityFileNotices: View {
    let title: String
    let notices: [CapabilityFilePreview.Notice]
    let symbolName: String
    let color: Color

    var body: some View {
        CapabilityPart(title) {
            ForEach(notices) { notice in
                if notice.id != notices.first?.id { Divider().padding(.leading, 32) }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: symbolName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(color)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(notice.title).font(Stanford.ui(15)).foregroundStyle(Stanford.black)
                        Text(notice.message).font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10)
                .accessibilityElement(children: .combine)
            }
        }
    }
}
