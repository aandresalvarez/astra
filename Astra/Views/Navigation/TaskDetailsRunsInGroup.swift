import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// Where the project commands of the open task run, and the servers it can use.
struct TaskDetailsRunsInGroup: View {
    let task: AgentTask
    let workspace: Workspace
    let model: TaskDetailsModel
    let relay: TaskDetailsRelay
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if task.isLive, workspace.isLive {
            TaskDetailsGroup(title: "Runs in") {
                TaskDetailsPlaceRows(task: task, workspace: workspace, model: model, docker: model.docker)
                TaskDetailsServerRows(
                    servers: model.servers(for: workspace), edit: isArchived ? nil : relay.actions.editServer
                )
            }
        }
    }
}

/// Where this task runs, where new tasks start when that is another place, and
/// the field for an image the person names.
private struct TaskDetailsPlaceRows: View {
    let task: AgentTask
    let workspace: Workspace
    let model: TaskDetailsModel
    @ObservedObject var docker: WorkspaceDockerViewModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isWorkspaceArchived) private var isArchived
    @State private var isExpanded = false

    var body: some View {
        if task.isLive, workspace.isLive { rows }
    }

    @ViewBuilder
    private var rows: some View {
        let isLoaded = model.containers(for: task) != nil
        let presentation = isLoaded ? docker.presentation : nil
        let place = isLoaded
            ? TaskDetailsPlace(docker.selectedEnvironment)
            : TaskDetailsPlace(task: task, workspace: workspace)
        if let presentation {
            TaskDetailsContainerRows(
                place: place, presentation: presentation,
                state: TaskDetailsPlace.state(value: presentation.value, selectedTitle: docker.selectedTitle),
                isExpanded: $isExpanded,
                onSelect: docker.select, onStage: docker.selectBuildStage,
                onVerb: { docker.perform($0) },
                onFix: { fix in Task { await docker.fix(fix) } },
                onNameImage: nameImage
            )
            // Nothing new starts in an archived workspace.
            if !isArchived { newWorkRows(place: place) }
        } else {
            TaskDetailsRow(symbolName: place.symbolName, title: place.title, titleTruncation: .middle)
                .help(place == .thisMac ? "Project commands run on this Mac" : place.title)
        }
        if isArchived {
            EmptyView()
        } else if model.showsImageField(for: task, in: workspace) {
            RailContainerImageComposer(
                viewModel: docker, workspace: workspace,
                scope: TaskDetailsPlace.imageScope(isDraft: task.status == .draft)
            )
            .id(workspace.id)
            .padding(.leading, TaskDetailsLayout.textInset)
            .padding(.vertical, 6)
        } else if model.needsImageRow(for: task, in: workspace) {
            Button(action: nameImage) {
                TaskDetailsVerbRow(symbolName: "shippingbox", title: TaskDetailsPlace.runInContainer)
            }
            .buttonStyle(TaskDetailsRowButtonStyle())
            .help("Choose a container image for new tasks in this workspace")
        }
    }

    private func nameImage() {
        withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) { model.nameImage(for: task, in: workspace) }
    }

    /// Beside a task in the same place there is nothing to tell apart, so then
    /// the row is one of the details.
    @ViewBuilder
    private func newWorkRows(place: TaskDetailsPlace) -> some View {
        let newPlace = TaskDetailsPlace(newWorkIn: workspace)
        let opened = model.newWorkContainers(for: workspace)
        if isExpanded || opened != nil || newPlace != place {
            TaskDetailsNewWorkRows(place: newPlace, docker: opened) { isShown in
                withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) {
                    model.showNewWork(isShown, in: workspace)
                }
            }
        }
    }
}

/// Where new tasks of the workspace start. Opening it brings the menu.
private struct TaskDetailsNewWorkRows: View {
    static let title = "New tasks"

    let place: TaskDetailsPlace
    let docker: WorkspaceDockerViewModel?
    let show: (Bool) -> Void

    var body: some View {
        if let docker {
            Opened(place: place, docker: docker, show: show)
        } else {
            Button { show(true) } label: {
                TaskDetailsRow(
                    symbolName: place.symbolName, title: Self.title, value: place.title,
                    accessory: .disclosure(isExpanded: false)
                )
            }
            .buttonStyle(TaskDetailsRowButtonStyle())
            .help("New tasks in this workspace run in: \(place.title)")
        }
    }

    private struct Opened: View {
        let place: TaskDetailsPlace
        @ObservedObject var docker: WorkspaceDockerViewModel
        let show: (Bool) -> Void

        var body: some View {
            if let presentation = docker.presentation {
                TaskDetailsContainerRows(
                    heading: TaskDetailsNewWorkRows.title, place: place, presentation: presentation,
                    state: presentation.isWorking ? presentation.value : place.title,
                    isExpanded: Binding(get: { true }, set: show),
                    onSelect: docker.select, onStage: docker.selectBuildStage,
                    onVerb: { docker.perform($0) },
                    onFix: { fix in Task { await docker.fix(fix) } }
                )
            } else {
                TaskDetailsRow(
                    symbolName: place.symbolName, title: TaskDetailsNewWorkRows.title, value: place.title,
                    accessory: .disclosure(isExpanded: true)
                )
            }
        }
    }
}

/// The place by name, with the menu that changes it, its details and a problem
/// with its fix.
struct TaskDetailsContainerRows: View {
    typealias Presentation = WorkspaceContainerPresentation

    /// What runs in the place. Nil for the open task: then the place is the title.
    var heading: String?
    let place: TaskDetailsPlace
    let presentation: Presentation
    let state: String
    @Binding var isExpanded: Bool
    var onSelect: (String) -> Void = { _ in }
    var onStage: (String) -> Void = { _ in }
    var onVerb: (Presentation.Detail.Verb) -> Void = { _ in }
    var onFix: (Presentation.Fix) -> Void = { _ in }
    /// Adds "Run in a container…" at the end of the menu.
    var onNameImage: (() -> Void)?

    private static let nameImageID = "name-an-image"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The place is then only a fact: no menu, no fix and no verbs.
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        placeRow
        if let problem = presentation.problem { problemRow(problem) }
        if isExpanded { details }
    }

    /// The menu is not part of the button, so the row is a button on each side
    /// of it.
    private var placeRow: some View {
        HStack(spacing: 6) {
            Button(action: toggle) {
                TaskDetailsRow(symbolName: place.symbolName, title: heading ?? place.title, titleTruncation: .middle)
            }
            .buttonStyle(TaskDetailsRowButtonStyle())
            .accessibilityLabel(heading.map { "\($0) run in \(place.title)" } ?? "Runs in \(place.title)")
            .accessibilityHint(isExpanded ? "Hides the details" : "Shows the details")
            .help(presentation.help)
            if isArchived {
                Text(state)
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.textSecondary)
                    .lineLimit(1)
            } else if !state.isEmpty || !presentation.options.isEmpty {
                RailMenuButton(
                    title: state, items: Self.menu(presentation.options, namesImage: onNameImage != nil),
                    help: presentation.help,
                    accessibilityLabel: heading == nil ? "Change where this task runs" : "Change where new tasks run"
                ) { id in
                    if id == Self.nameImageID { onNameImage?() } else { onSelect(id) }
                }
                .fixedSize(horizontal: heading == nil, vertical: true)
                // The name of an image can be longer than the column.
                .frame(maxWidth: heading == nil ? nil : 130, alignment: .trailing)
            }
            Button(action: toggle) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(Stanford.ui(9, weight: .semibold))
                    .foregroundStyle(Stanford.textTertiary)
                    .frame(width: 10, height: TaskDetailsLayout.rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
    }

    /// Without a container to choose there is no menu, and the image has a row
    /// of its own.
    static func menu(_ options: [Presentation.Option], namesImage: Bool) -> [RailMenuButton.Item] {
        guard !options.isEmpty else { return [] }
        return options.map {
            .init(
                id: $0.id,
                title: $0.id == Presentation.Option.hostID ? TaskDetailsPlace.thisMac.title : $0.title,
                isSelected: $0.isSelected
            )
        } + (namesImage ? [.init(id: nameImageID, title: TaskDetailsPlace.runInContainer, isSelected: false)] : [])
    }

    private func toggle() {
        withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) { isExpanded.toggle() }
    }

    /// The verb of the fix is the only thing with color.
    private func problemRow(_ problem: Presentation.Problem) -> some View {
        HStack(spacing: TaskDetailsLayout.iconSpacing) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: TaskDetailsLayout.iconWidth)
            Text(problem.title).lineLimit(2)
            Spacer(minLength: 4)
            if problem.isFixing {
                ProgressView().controlSize(.mini)
            } else if !isArchived {
                TaskDetailsVerb(problem.fix.title) { onFix(problem.fix) }.fixedSize()
            }
        }
        .font(Stanford.ui(13))
        .frame(maxWidth: .infinity, minHeight: TaskDetailsLayout.rowHeight, alignment: .leading)
        .help(problem.detail)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let problem = presentation.problem {
                Text(problem.detail)
                    .foregroundStyle(Stanford.textSecondary)
                    .lineLimit(14)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(presentation.details) { detail($0) }
            if presentation.isContainer {
                Text("Project commands run in the container. The AI provider and your connected accounts stay on this Mac.")
                    .foregroundStyle(Stanford.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(Stanford.ui(12))
        .padding(.leading, TaskDetailsLayout.textInset)
        .padding(.vertical, 4)
    }

    private func detail(_ detail: Presentation.Detail) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            // Many values leave no room for the verb on their line.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    fact(detail).fixedSize()
                    Spacer(minLength: 0)
                    verb(of: detail)
                }
                VStack(alignment: .trailing, spacing: 1) {
                    fact(detail).frame(maxWidth: .infinity, alignment: .leading)
                    verb(of: detail)
                }
            }
            if let note = detail.note {
                Text(note)
                    .foregroundStyle(Stanford.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .help(detail.help ?? detail.value)
    }

    private func fact(_ detail: Presentation.Detail) -> some View {
        HStack(spacing: 8) {
            Text(detail.key)
                .foregroundStyle(Stanford.textSecondary)
                .lineLimit(1)
                .layoutPriority(1)
            if detail.choices.isEmpty || isArchived {
                Text(detail.value).lineLimit(1).truncationMode(.middle)
            } else {
                RailMenuButton(
                    title: detail.value,
                    items: detail.choices.map { .init(id: $0, title: $0, isSelected: $0 == detail.value) },
                    help: "Build another stage of the Dockerfile", accessibilityLabel: "\(detail.key): \(detail.value)",
                    onSelect: onStage
                )
            }
        }
    }

    @ViewBuilder
    private func verb(of detail: Presentation.Detail) -> some View {
        if let verb = detail.verb, !isArchived {
            TaskDetailsVerb(verb.title) { onVerb(verb) }
                .fixedSize()
                .accessibilityLabel("\(verb.title) \(detail.key)")
        }
    }
}

struct TaskDetailsServerRows: View {
    let servers: [SSHConnection]
    let edit: ((SSHConnection) -> Void)?

    @State private var showsAll = false

    var body: some View {
        let count = TaskDetailsShortList.visibleCount(
            of: servers.count, limit: TaskDetailsShortList.serverLimit, showsAll: showsAll
        )
        ForEach(servers.prefix(count)) { server in
            let row = TaskDetailsRow(
                symbolName: "network", title: WorkspaceRemoteServerText.title(server), titleTruncation: .middle
            )
            if let edit {
                Button { edit(server) } label: { row }
                    .buttonStyle(TaskDetailsRowButtonStyle())
                    .help("Edit \(WorkspaceRemoteServerText.detail(server))")
            } else {
                row.help(WorkspaceRemoteServerText.detail(server))
            }
        }
        if count < servers.count {
            TaskDetailsShowAllButton(count: servers.count) { showsAll = true }
        }
    }
}
