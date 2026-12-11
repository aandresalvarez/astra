import SwiftUI
import ASTRACore

/// The Runtime step when this Mac has no AI runtime: three numbered steps,
/// the recommended runtime with its copyable install command, the others
/// behind "More runtimes", and Check again. Renders
/// `OnboardingRuntimeInstallGuidePresentation`; `RuntimeSetupModel` owns
/// probing, copying and re-checking, and swaps this view for the chooser as
/// soon as a check finds a runtime.
struct OnboardingRuntimeInstallGuideView: View {
    @ObservedObject var model: RuntimeSetupModel
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsMoreRuntimes = false

    private typealias Guide = OnboardingRuntimeInstallGuidePresentation

    private var entries: [OnboardingRuntimeInstallGuideEntry] {
        model.installGuideEntries
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            stepList
            runtimeCard
        }
    }

    // MARK: - Steps

    private var stepList: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Guide.steps) { step in
                HStack(spacing: 10) {
                    Text("\(step.number)")
                        .font(Stanford.caption(11).weight(.semibold))
                        .foregroundStyle(Stanford.textSecondary)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Stanford.inlineCodeBackground))
                        .accessibilityHidden(true)
                    Text(step.text)
                        .font(Stanford.body(13))
                        .foregroundStyle(Stanford.readingText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Step \(step.number): \(step.text)")
                    if step.opensTerminal {
                        Button {
                            model.openTerminalForInstall()
                        } label: {
                            Label(Guide.openTerminalTitle, systemImage: "terminal")
                        }
                        .font(Stanford.body(12).weight(.medium))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Opens the Terminal app")
                    }
                }
            }
        }
    }

    // MARK: - Runtimes

    private var runtimeCard: some View {
        let more = Guide.more(entries)
        return VStack(spacing: 0) {
            if let recommended = Guide.recommended(entries) {
                entryRow(recommended)
            }
            if !more.isEmpty {
                SubtleDivider()
                moreToggle(count: more.count)
                moreRows(more)
            }
            SubtleDivider()
            recheckFooter
        }
        .background(Stanford.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        }
    }

    /// The other runtimes stay in the view tree while collapsed (zero
    /// height, hidden, disabled) rather than being inserted on expand. On
    /// macOS 27.2, once an accessibility client such as VoiceOver or UI
    /// automation has read this sheet, reading `ForEach` rows inserted
    /// after that read overflows the stack in SwiftUI's label lookup and
    /// crashes ASTRA. Rows that were there from the start read safely.
    private func moreRows(_ more: [OnboardingRuntimeInstallGuideEntry]) -> some View {
        VStack(spacing: 0) {
            ForEach(more) { entry in
                SubtleDivider()
                entryRow(entry)
            }
        }
        .frame(height: showsMoreRuntimes ? nil : 0, alignment: .top)
        .clipped()
        .opacity(showsMoreRuntimes ? 1 : 0)
        .disabled(!showsMoreRuntimes)
        .accessibilityHidden(!showsMoreRuntimes)
    }

    private func entryRow(_ entry: OnboardingRuntimeInstallGuideEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .font(Stanford.body(14).weight(.semibold))
                        .foregroundStyle(Stanford.readingText)
                    Text(entry.detail)
                        .font(Stanford.caption(12))
                        .foregroundStyle(Stanford.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                if let url = entry.installPageURL {
                    Button {
                        openURL(url)
                    } label: {
                        Label(Guide.installPageTitle, systemImage: "arrow.up.right.square")
                            .font(Stanford.caption(12).weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Stanford.interactive)
                    .help(url.absoluteString)
                    .accessibilityLabel("Open the \(entry.title) install page")
                }
            }

            if let command = entry.command {
                commandBox(command, for: entry)
            } else {
                Text(Guide.pageOnlyNote)
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.textSecondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func commandBox(_ command: String, for entry: OnboardingRuntimeInstallGuideEntry) -> some View {
        let isCopied = model.lastCopiedInstallCommand == entry.id
        return HStack(spacing: 10) {
            Text(command)
                .font(Stanford.mono(12))
                .foregroundStyle(Stanford.readingText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("\(entry.title) install command: \(command)")
            Button {
                model.copyInstallCommand(for: entry.id)
            } label: {
                Label(
                    Guide.copyButtonTitle(for: entry.id, lastCopied: model.lastCopiedInstallCommand),
                    systemImage: isCopied ? "checkmark" : "doc.on.doc"
                )
            }
            .font(Stanford.body(12).weight(.medium))
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Copy the command, then paste it into Terminal")
            .accessibilityLabel(Guide.copyAccessibilityLabel(for: entry, lastCopied: model.lastCopiedInstallCommand))
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(Stanford.inlineCodeBackground)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous))
    }

    private func moreToggle(count: Int) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                showsMoreRuntimes.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "chevron.right")
                    .font(Stanford.ui(10, weight: .semibold))
                    .rotationEffect(.degrees(showsMoreRuntimes ? 90 : 0))
                Text(Guide.moreTitle(count: count))
                    .font(Stanford.caption(11).weight(.semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Stanford.textSecondary)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More runtimes, \(count)")
        .accessibilityValue(showsMoreRuntimes ? "Expanded" : "Collapsed")
    }

    private var recheckFooter: some View {
        HStack(spacing: 10) {
            Text(Guide.recheckPrompt)
                .font(Stanford.caption(11))
                .foregroundStyle(Stanford.textSecondary)
            Spacer(minLength: 12)
            if model.isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
            Button {
                model.refresh(force: true)
            } label: {
                Label(
                    model.isRefreshing ? Guide.checkingTitle : Guide.recheckTitle,
                    systemImage: "arrow.clockwise"
                )
            }
            .font(Stanford.body(12).weight(.medium))
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(model.isRefreshing)
            .help("Looks for a runtime on this Mac again")
            .accessibilityLabel("Check again for an installed runtime")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
    }
}
