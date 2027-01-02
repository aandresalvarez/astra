import SwiftUI

/// The open page of "All capabilities": the list, a capability, a connection, a
/// new one of both, or what a file brings.
///
/// It has no query. `CapabilityDirectory` reads the list off the main actor,
/// and says when something changed.
///
/// The window builds it again for each piece of a streamed answer, so it is
/// compared by what it shows.
struct AllCapabilitiesPages: View, Equatable {
    let state: CapabilityPagesState
    let actions: CapabilityPageActions

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state === rhs.state && lhs.actions.workspaces == rhs.actions.workspaces
            && lhs.actions.currentWorkspace == rhs.actions.currentWorkspace
    }

    @Environment(CapabilityDirectory.self) private var directory
    @Environment(\.capabilityAttention) private var attention

    /// A page starts again at each visit, also the one that is open. Its open
    /// question and what is typed as a key go with the old one.
    private struct Visit: Hashable {
        let route: CapabilityRoute
        let number: Int
    }

    var body: some View {
        // A long message must not make the smallest window taller.
        GeometryReader { geometry in
            VStack(spacing: 0) {
                CapabilityFailureBanner(state: state)
                page.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(Stanford.workspaceContent)
        .environment(\.capabilityPageDone, state.done)
        .task(id: state.visit) { await actions.checkWorkspaces() }
    }

    @ViewBuilder
    private var page: some View {
        let visit = Visit(route: state.route, number: state.visit)
        switch state.route {
        case .list:
            AllCapabilitiesList(
                state: state, entries: directory.isLoaded ? directory.entries : nil, needsYou: needsYou, actions: actions
            )
        case .capability(let id):
            if let entry = directory.entry(id) {
                CapabilityPage(state: state, entry: entry, actions: actions).id(visit)
            } else {
                missing("This capability is not here any more.")
            }
        case .connection(let id, of: let packageID):
            if let entry = directory.entry(packageID), let connection = directory.connection(id) {
                ConnectionPage(state: state, entry: entry, connection: connection, actions: actions).id(visit)
            } else {
                missing("This connection is not here any more.")
            }
        case .newConnection(of: let packageID):
            if let entry = directory.entry(packageID) {
                ConnectionPageNew(state: state, entry: entry, actions: actions)
                    .id(visit)
                    // It can be the page after a new capability.
                    .onAppear { state.newArrived() }
            } else {
                missing("This capability is not here any more.")
            }
        case .new:
            CapabilityNewPage(state: state, route: state.route, actions: actions).id(visit)
        case .edit(let id):
            let entry = directory.entry(id).flatMap { $0.isInstalled ? $0 : nil }
            // It can be removed in another window. What the person typed stays.
            if entry != nil || state.holdsText(at: state.route) {
                CapabilityNewPage(state: state, route: state.route, entry: entry, actions: actions).id(visit)
            } else {
                missing("This capability is not here any more.")
            }
        case .file:
            if let file = state.file {
                CapabilityFilePage(state: state, file: file, actions: actions).id(visit)
            } else {
                missing("This file is not open any more.")
            }
        }
    }

    /// Something was removed in another window, or the list does not have a new
    /// one yet.
    @ViewBuilder
    private func missing(_ text: String) -> some View {
        if directory.isLoaded, !state.isWaitingForNew {
            VStack(spacing: 8) {
                Text(text).font(Stanford.ui(15)).foregroundStyle(Stanford.textSecondary)
                WorkspacePageVerb("See all capabilities") { state.show(.list) }
            }
        } else {
            ProgressView().controlSize(.small).accessibilityLabel("Loading").task(id: state.visit) { await findNew() }
        }
    }

    /// The list reads again by itself when something is added. This one says
    /// when it is done, for something new that it leaves out.
    private func findNew() async {
        guard state.isWaitingForNew else { return }
        let route = state.route
        directory.reload()
        await directory.settle()
        // Once it is there, its page says so.
        if !Task.isCancelled, state.route == route, !isListed(route) { state.newArrived() }
    }

    private func isListed(_ route: CapabilityRoute) -> Bool {
        switch route {
        case .list, .new, .file: true
        case .capability(let id), .newConnection(of: let id), .edit(let id): directory.entry(id) != nil
        case .connection(let id, of: let packageID): directory.entry(packageID) != nil && directory.connection(id) != nil
        }
    }

    private var needsYou: Set<String> {
        guard let attention else { return [] }
        return Set(directory.entries.lazy.filter { entry in
            attention.problem(forCapability: entry.id) != nil
                || entry.connections.contains { attention.problem(forConnection: $0.id) != nil }
        }.map(\.id))
    }
}
