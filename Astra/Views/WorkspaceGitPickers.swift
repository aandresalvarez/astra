import SwiftUI
import SwiftData
import ASTRACore
import ASTRAGitContracts
import ASTRAModels

enum WorkspaceGitPanelPresentation {

    /// The steps that are left, with readiness from the Git model: counts of
    /// ahead and behind alone do not say what is possible.
    @MainActor
    static func footerActions(for viewModel: WorkspaceGitViewModel) -> [String] {
        let branch = viewModel.currentBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkspaceRailSectionPresentation.footerActions(.init(
            branch: branch.isEmpty || branch == "unknown" ? nil : branch,
            changedFileCount: viewModel.statusFiles.count,
            aheadCount: viewModel.pushableCommitCount,
            canStartPullRequest: viewModel.canStartPullRequest,
            openPullRequestLabel: viewModel.openPullRequest.map { "#\($0.number)" }
        ))
    }
}

// MARK: - Shared popover metrics

/// Shared geometry for the two row-selector popovers (Branch and Working in)
/// so both read as one component family and branch/worktree names stop
/// truncating at narrow widths.
private enum RepoPopover {
    static let width: CGFloat = 280
    static let rowVerticalPadding: CGFloat = 6
    static let listMaxHeight: CGFloat = 200
}

// MARK: - Repository picker

struct RepositoryPickerPopoverView: View {
    @ObservedObject var viewModel: WorkspaceGitViewModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Active repository")
                    .font(Stanford.caption(10).weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            Divider()

            if !viewModel.canChangeActiveCodePath {
                Label(viewModel.activeCodePathChangeBlockedMessage, systemImage: "lock")
                    .font(Stanford.caption(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(12)
                Divider()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if viewModel.repositories.isEmpty {
                        Text("No configured path contains a git repository.")
                            .font(Stanford.caption(11))
                            .foregroundStyle(.secondary)
                            .padding(12)
                    } else {
                        ForEach(viewModel.repositories) { repo in
                            repositoryRow(repo)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: RepoPopover.listMaxHeight)
        }
        .frame(width: RepoPopover.width)
    }

    private func repositoryRow(_ repo: GitRepositoryInfo) -> some View {
        let isActive = repo.path == viewModel.selectedRepository?.path
        return Button {
            viewModel.selectRepository(repo)
            onClose()
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "folder")
                    .font(Stanford.ui(11))
                    .foregroundStyle(isActive ? Stanford.lagunita : .secondary)
                    .frame(width: 16)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(repo.name)
                        .font(Stanford.body(12.5).weight(isActive ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(repo.subtitle.isEmpty ? WorkspacePathPresentation.abbreviatePath(repo.path) : repo.subtitle)
                        .font(Stanford.caption(10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 6)

                if isActive {
                    Image(systemName: "checkmark")
                        .font(Stanford.ui(10, weight: .bold))
                        .foregroundStyle(Stanford.lagunita)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, RepoPopover.rowVerticalPadding)
            .background(Color.primary.opacity(isActive ? 0.04 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.canChangeActiveCodePath)
        .help(repo.path)
    }
}

// MARK: - Branch picker

struct BranchPickerPopoverView: View {
    @ObservedObject var viewModel: WorkspaceGitViewModel
    @State private var searchText = ""
    @State private var showingCreateForm = false

    var body: some View {
        VStack(spacing: 0) {
            if showingCreateForm {
                createForm
            } else {
                pickerList
            }
        }
    }

    private var createForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    showingCreateForm = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(Stanford.ui(11, weight: .bold))
                        Text("Back")
                            .font(Stanford.caption(11))
                    }
                    .foregroundStyle(Stanford.lagunita)
                }
                .buttonStyle(.plain)

                Spacer()

                Text("New Branch")
                    .font(Stanford.ui(12, weight: .bold))
            }

            TextField("Branch name…", text: $viewModel.newBranchName)
                .textFieldStyle(.roundedBorder)
                .font(Stanford.body(12))
                .controlSize(.small)

            Button {
                viewModel.createAndCheckoutBranch()
                showingCreateForm = false
            } label: {
                Text("Create & Checkout")
                    .font(Stanford.ui(12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(viewModel.newBranchName.isEmpty ? Stanford.sandstone : Stanford.lagunita)
                    )
            }
            .buttonStyle(.plain)
            .disabled(viewModel.newBranchName.isEmpty)
        }
        .padding(12)
        .frame(width: RepoPopover.width)
    }

    private var pickerList: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(Stanford.ui(11))
                TextField("Search branches", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(Stanford.ui(12))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .padding(.horizontal, 8)
            .padding(.top, 8)

            Divider().padding(.top, 2)

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    let filtered = viewModel.branches.filter {
                        searchText.isEmpty ? true : $0.localizedCaseInsensitiveContains(searchText)
                    }

                    if filtered.isEmpty {
                        Text("No branches found")
                            .font(Stanford.caption(11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(filtered, id: \.self) { branch in
                            Button {
                                viewModel.checkout(branch: branch)
                                viewModel.showBranchPickerPopover = false
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(Stanford.ui(11))
                                        .foregroundStyle(.secondary)

                                    Text(branch)
                                        .font(Stanford.body(12.5).weight(branch == viewModel.currentBranch ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    Spacer()

                                    if branch == viewModel.currentBranch {
                                        Image(systemName: "checkmark")
                                            .font(Stanford.ui(10, weight: .bold))
                                            .foregroundStyle(Stanford.lagunita)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, RepoPopover.rowVerticalPadding)
                                .background(Color.primary.opacity(branch == viewModel.currentBranch ? 0.04 : 0))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxHeight: RepoPopover.listMaxHeight)

            Divider()

            Button {
                showingCreateForm = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(Stanford.ui(10, weight: .bold))
                    Text("Create and checkout branch…")
                        .font(Stanford.caption(11.5).weight(.medium))
                }
                .foregroundStyle(Stanford.lagunita)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: RepoPopover.width)
    }
}

// MARK: - Working location picker

/// Quick switcher for the checkout new chats run in. Mirrors the branch
/// picker's popover grammar so both row selectors feel identical, and hands
/// off to the full management sheet for create/remove.
struct WorktreeLocationPopoverView: View {
    @ObservedObject var viewModel: WorkspaceGitViewModel
    let onClose: () -> Void

    private var secondaryWorktrees: [GitWorktreeInfo] {
        viewModel.worktrees.filter { !$0.isPrimary }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Working location")
                    .font(Stanford.caption(10).weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            Divider()

            if !viewModel.canChangeActiveCodePath {
                Label(viewModel.activeCodePathChangeBlockedMessage, systemImage: "lock")
                    .font(Stanford.caption(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(12)
                Divider()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    locationRow(
                        icon: "house",
                        title: "Root",
                        isActive: !viewModel.isUsingWorktree
                    ) {
                        viewModel.switchToRoot()
                        onClose()
                    }

                    ForEach(secondaryWorktrees) { worktree in
                        locationRow(
                            icon: "arrow.triangle.branch",
                            title: worktree.displayName,
                            isActive: viewModel.activeWorkingPath == worktree.path
                        ) {
                            viewModel.switchWorkingLocation(to: worktree)
                            onClose()
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: RepoPopover.listMaxHeight)

            Divider()

            Button {
                onClose()
                viewModel.isManagingWorktrees = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.split.2x1")
                        .font(Stanford.ui(10, weight: .bold))
                    Text("Manage worktrees…")
                        .font(Stanford.caption(11.5).weight(.medium))
                }
                .foregroundStyle(Stanford.lagunita)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: RepoPopover.width)
    }

    @ViewBuilder
    private func locationRow(
        icon: String,
        title: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(Stanford.ui(11))
                    .foregroundStyle(isActive ? Stanford.lagunita : .secondary)
                    .frame(width: 16)

                Text(title)
                    .font(Stanford.body(12.5))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                if isActive {
                    Image(systemName: "checkmark")
                        .font(Stanford.ui(10, weight: .bold))
                        .foregroundStyle(Stanford.lagunita)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, RepoPopover.rowVerticalPadding)
            .background(Color.primary.opacity(isActive ? 0.04 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.canChangeActiveCodePath)
    }
}
