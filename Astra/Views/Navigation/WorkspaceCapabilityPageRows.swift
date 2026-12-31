import SwiftUI

/// The first lines: what the switches do, and where accounts and keys are.
struct WorkspaceCapabilityPageHeader: View {
    let isEmpty: Bool
    let onOpenAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            WorkspacePageHeader(title: WorkspaceCapabilityWords.title) {
                WorkspaceSectionAddButton(title: WorkspaceCapabilityWords.add, action: onOpenAll)
            }
            note
        }
    }

    @ViewBuilder
    private var note: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 5) { sentence; link }
            VStack(alignment: .leading, spacing: 4) { sentence; link }
        }
    }

    private var sentence: some View {
        Text(isEmpty ? WorkspaceCapabilityWords.emptyDetail : WorkspaceCapabilityWords.detail)
            .font(Stanford.ui(15))
            .foregroundStyle(Stanford.textSecondary)
    }

    private var link: some View {
        Button(WorkspaceCapabilityWords.allCapabilities, action: onOpenAll)
            .buttonStyle(.plain)
            .font(Stanford.ui(15, weight: .semibold))
            .foregroundStyle(Stanford.interactive)
    }
}

/// A capability, with its connections below it when there is more than one.
struct WorkspaceCapabilitySection: View {
    let section: WorkspaceCapabilityLayout.Section
    let isFirst: Bool
    let workspaceID: UUID
    let workspaceName: String
    let state: WorkspaceCapabilityPageState
    let attention: CapabilityAttentionModel?
    let actions: WorkspaceCapabilityActions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var group: WorkspaceCapabilityGroup { section.group }
    private var mark: CapabilityMark {
        CapabilityMark(capabilityID: group.id, name: group.item.name, symbolName: group.item.symbolName)
    }
    /// A sign-in or a program of the capability, never one of its connections.
    private var problem: CapabilityProblem? {
        group.item.isOn ? attention?.problem(forCapability: group.id, in: workspaceID) : nil
    }

    var body: some View {
        rows
        WorkspaceCapabilityMessage(message: state.changes.messages[group.id])
    }

    @ViewBuilder
    private var rows: some View {
        if group.item.takesConnections, section.connections.count == 1 {
            connection(section.connections[0], isMerged: true)
        } else if group.item.takesConnections {
            header
            ForEach(section.connections) { connection($0, isMerged: false) }
            if section.folded > 0 {
                WorkspaceCapabilityFoldLine(
                    title: WorkspaceCapabilityWords.otherConnections(section.folded, hasOwn: !section.connections.isEmpty),
                    isIndented: true
                ) { withMotion { _ = state.openGroups.insert(group.id) } }
            }
        } else {
            single
        }
    }

    // MARK: A capability without connections

    @ViewBuilder
    private var single: some View {
        let isOpen = state.openRow == group.id
        if let problem {
            broken(problem, isOn: group.item.isOn, isIndented: false) { actions.turn(group, on: $0) }
        } else {
            CapabilitySwitchRow(
                title: group.item.name,
                detail: WorkspaceCapabilityWords.obstacle(group.item.obstacle) ?? group.item.detail,
                wrapsDetail: group.item.obstacle != nil,
                mark: mark, isFirst: isFirst,
                isOn: group.item.canSwitch ? group.item.isOn : nil,
                switchHelp: WorkspaceCapabilityWords.switchHelp(isOn: group.item.isOn, workspace: workspaceName),
                isOpen: isOpen,
                onSwitch: { actions.turn(group, on: $0) },
                onToggleOpen: { withMotion { actions.open(group) } },
                values: {
                    update
                    if group.item.isOn, !group.item.canSwitch, group.item.obstacle == nil {
                        WorkspaceCapabilityValue(WorkspaceCapabilityWords.alwaysOn, isQuiet: true)
                            .help(WorkspaceCapabilityWords.alwaysOnHelp)
                    }
                },
                details: {
                    if !group.item.includes.isEmpty {
                        CapabilityDetailLine("Includes") {
                            WorkspaceCapabilityValue(group.item.includes)
                            WorkspacePageVerb(WorkspaceCapabilityWords.seeAll) { actions.seeAll(group) }
                        }
                    }
                }
            )
        }
    }

    // MARK: A capability with connections

    @ViewBuilder
    private var header: some View {
        let hasConnection = section.connections.contains(where: \.isOn)
        if let problem {
            broken(problem, isOn: nil, isIndented: false) { _ in }
        } else {
            CapabilitySwitchRow(
                title: group.item.name, detail: WorkspaceCapabilityWords.detail(of: group),
                wrapsDetail: group.item.obstacle != nil, mark: mark, isFirst: isFirst,
                // The switches are below. Only a capability that is on without a
                // connection has one here, or nothing could turn it off.
                isOn: group.item.isOn && !hasConnection ? true : nil,
                switchHelp: WorkspaceCapabilityWords.switchHelp(isOn: true, workspace: workspaceName),
                onSwitch: { actions.turn(group, on: $0) },
                values: {
                    update
                    if section.connections.isEmpty {
                        CapabilityQuietButton(WorkspaceCapabilityWords.setUp, style: .bordered) {
                            actions.addConnection(to: group)
                        }
                        .help("Set up a \(group.item.name) connection")
                    }
                },
                details: { EmptyView() }
            )
        }
    }

    @ViewBuilder
    private func connection(_ connection: WorkspaceCapabilityGroup.Connection, isMerged: Bool) -> some View {
        let row = connection.id.uuidString
        // Somebody who comes from the page of a capability with one connection
        // finds that row open.
        let isOpen = state.openRow == row || (isMerged && state.openRow == group.id)
        let broken = connection.isOn ? attention?.problem(forConnection: connection.id, in: workspaceID) : nil
        if let problem = broken ?? (isMerged ? problem : nil) {
            self.broken(problem, isOn: connection.isOn, isIndented: !isMerged) {
                actions.turn(connection, of: group, on: $0)
            }
        } else {
            CapabilitySwitchRow(
                title: isMerged ? group.item.name : connection.name,
                detail: isMerged
                    ? WorkspaceCapabilityWords.detail(of: group, merging: connection)
                    : WorkspaceCapabilityWords.detail(of: connection),
                wrapsDetail: connection.obstacle != nil || (isMerged && group.item.obstacle != nil),
                mark: isMerged ? mark : nil, isFirst: isMerged && isFirst,
                isOn: connection.isOn,
                switchHelp: WorkspaceCapabilityWords.switchHelp(
                    isOn: connection.isOn, workspace: workspaceName, connection: connection
                ),
                isOpen: isOpen,
                onSwitch: { actions.turn(connection, of: group, on: $0) },
                onToggleOpen: { withMotion { state.openRow = isOpen ? nil : row } },
                values: { values(of: connection, isMerged: isMerged, isOpen: isOpen) },
                details: {
                    WorkspaceCapabilityConnectionDetails(
                        connection: connection, group: group, foldedOthers: isMerged ? section.folded : 0,
                        actions: actions,
                        onUnfold: { withMotion { _ = state.openGroups.insert(group.id) } }
                    )
                }
            )
        }
        WorkspaceCapabilityMessage(message: state.changes.messages[row])
        if let unsaved = actions.rows.unsavedProjects(of: connection.id, in: workspaceID) {
            WorkspaceCapabilityMessage(
                message: .init(text: WorkspaceCapabilityWords.unsavedProjects(unsaved), isFailure: true),
                verbs: [
                    (WorkspaceCapabilityWords.saveAgain, { actions.saveUnsavedProjects(of: connection, in: group) }),
                    (WorkspaceCapabilityWords.discard, { actions.discardUnsavedProjects(of: connection) })
                ]
            )
        }
    }

    @ViewBuilder
    private func values(of connection: WorkspaceCapabilityGroup.Connection, isMerged: Bool, isOpen: Bool) -> some View {
        if isMerged { update }
        if connection.isOn, !isOpen {
            WorkspaceCapabilityValue(connection.projects?.here ?? connection.cloudProject, isQuiet: true)
        }
        if connection.isDefault, group.usable.count > 1, group.usable.contains(connection) {
            CapabilityBadge(WorkspaceCapabilityWords.defaultBadge)
                .help(WorkspaceCapabilityWords.defaultHelp(connection.name))
        }
    }

    @ViewBuilder
    private var update: some View {
        if group.item.obstacle == .awaitsUpdate {
            CapabilityQuietButton(WorkspaceCapabilityWords.update, style: .bordered) { actions.update(group) }
                .help(WorkspaceCapabilityWords.updateHelp)
        }
    }

    // MARK: Broken

    /// The notice takes the place of the row. The switch stays beside it: what
    /// does not work can also be turned off.
    private func broken(
        _ problem: CapabilityProblem, isOn: Bool?, isIndented: Bool, onSwitch: @escaping (Bool) -> Void
    ) -> some View {
        // Level with the button of the notice. When the notice unfolds, the
        // switch stays where it was.
        let isUnfolded = attention.map { $0.step(of: problem) != .ask } ?? false
        return VStack(spacing: 0) {
            if !isFirst || isIndented { Divider().padding(.leading, isIndented ? 40 : 32) }
            HStack(alignment: isUnfolded ? .top : .center, spacing: 12) {
                CapabilityRepairNotice(problem: problem, place: .row)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let isOn {
                    Toggle(isOn: Binding(get: { isOn }, set: onSwitch)) { Text(problem.name) }
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(Stanford.interactive)
                        .help(WorkspaceCapabilityWords.switchHelp(isOn: isOn, workspace: workspaceName))
                        // As high as a notice with one line of text.
                        .frame(height: 62)
                        // Below the switches of the other rows, which have an arrow.
                        .padding(.trailing, 32)
                }
            }
            .padding(.leading, isIndented ? 40 : 0)
        }
    }

    private func withMotion(_ change: () -> Void) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18), change)
    }
}

/// What this workspace changes for itself, and the way to everything else.
private struct WorkspaceCapabilityConnectionDetails: View {
    let connection: WorkspaceCapabilityGroup.Connection
    let group: WorkspaceCapabilityGroup
    /// The connections of other workspaces that no row shows.
    let foldedOthers: Int
    let actions: WorkspaceCapabilityActions
    let onUnfold: () -> Void

    private static let fieldWidth: CGFloat = 280

    var body: some View {
        if connection.isOn, let projects = connection.projects {
            CapabilityDetailLine("Projects") {
                VStack(alignment: .leading, spacing: 4) {
                    CapabilityCommitField(
                        "Projects of \(connection.name)", prompt: WorkspaceCapabilityWords.projectsPrompt(projects),
                        value: projects.here, isRequired: false,
                        save: { actions.setProjects($0, for: connection, of: group) },
                        onLateFailure: { actions.keepUnsavedProjects(of: connection, reason: $0) }
                    )
                    .frame(maxWidth: Self.fieldWidth)
                    Text(WorkspaceCapabilityWords.projectsNote)
                        .font(Stanford.ui(12))
                        .foregroundStyle(Stanford.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if connection.isOn, !connection.cloudProject.isEmpty {
            CapabilityDetailLine("Project") { WorkspaceCapabilityValue(connection.cloudProject) }
        }
        CapabilityDetailLine("Connection") {
            WorkspaceCapabilityValue(WorkspaceCapabilityWords.connectionSummary(connection))
            WorkspacePageVerb(WorkspaceCapabilityWords.seeAll) { actions.seeAll(group, connection: connection) }
                .fixedSize()
        }
        HStack(spacing: 16) {
            if connection.isOn, connection.obstacle == nil, !connection.isDefault,
               group.connections.filter(\.isOn).count > 1 {
                WorkspacePageVerb(WorkspaceCapabilityWords.makeDefault) { actions.makeDefault(connection, of: group) }
                    .help(WorkspaceCapabilityWords.makeDefaultHelp)
            }
            if foldedOthers > 0 {
                WorkspacePageVerb(
                    WorkspaceCapabilityWords.otherConnections(foldedOthers, hasOwn: true), action: onUnfold
                )
            }
            WorkspacePageVerb(WorkspaceCapabilityWords.addAnother) { actions.addConnection(to: group) }
        }
        .padding(.top, 2)
    }
}

private struct WorkspaceCapabilityValue: View {
    let text: String
    let isQuiet: Bool

    init(_ text: String, isQuiet: Bool = false) {
        self.text = text
        self.isQuiet = isQuiet
    }

    var body: some View {
        if !text.isEmpty {
            Text(text)
                .font(Stanford.ui(13))
                .foregroundStyle(isQuiet ? Stanford.textSecondary : Stanford.black)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(text)
        }
    }
}

/// Rows that wait behind one line.
struct WorkspaceCapabilityFoldLine: View {
    let title: String
    let isIndented: Bool
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().padding(.leading, 40)
            Button(action: action) {
                HStack(spacing: 8) {
                    Text(title).font(Stanford.ui(13, weight: .semibold))
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Stanford.interactive)
                .padding(.leading, 40)
                .frame(height: WorkspacePageLayout.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

/// Something that failed on the way here, above the list.
struct WorkspaceCapabilityFailureLine: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Stanford.statusError)
                .accessibilityHidden(true)
            CapabilityErrorText(text)
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide this message")
            .accessibilityLabel("Hide this message")
        }
    }
}

/// Why a switch did not change, under its row.
private struct WorkspaceCapabilityMessage: View {
    let message: WorkspaceCapabilityChanges.Message?
    var verbs: [(title: String, action: () -> Void)] = []

    var body: some View {
        if let message {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: message.isFailure ? "exclamationmark.circle" : "info.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(message.isFailure ? Stanford.statusError : Stanford.statusWarn)
                    .accessibilityHidden(true)
                Text(message.text)
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.black)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(verbs, id: \.title) { verb in
                    WorkspacePageVerb(verb.title, action: verb.action).fixedSize()
                }
            }
            .padding(.leading, 40)
            .padding(.bottom, 12)
            .accessibilityElement(children: verbs.isEmpty ? .combine : .contain)
            .onAppear { AccessibilityNotification.Announcement(message.text).post() }
        }
    }
}
