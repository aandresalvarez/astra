import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Where the files of a workspace are, as plain values, so that the disk can be
/// read away from the main actor.
struct WorkspaceFilesPlaces: Hashable, Sendable {
    var primaryPath: String
    var additionalPaths: [String]
    var includeHidden = false
}

extension WorkspaceFilesPlaces {
    @MainActor
    init(of workspace: Workspace, preferences: WorkspaceFilesPreferences = WorkspaceFilesPreferences()) {
        self.init(
            primaryPath: workspace.primaryPath,
            additionalPaths: workspace.additionalPaths,
            includeHidden: preferences.showsHiddenFiles
        )
    }

    /// The folders in the order of the settings: the main one first. The index
    /// reads them in this order too, so the shelf and the page share its cache.
    var folders: [WorkspaceFilesFolder] {
        WorkspacePathPresentation.descriptors(primaryPath: primaryPath, additionalPaths: additionalPaths)
            .map { WorkspaceFilesFolder(path: $0.path, title: $0.title, isMain: $0.role == .primary) }
    }

    /// The folders as the tree lists them. What a person added is their work;
    /// the main folder, where tasks leave files, comes after it.
    var listedFolders: [WorkspaceFilesFolder] {
        let all = folders
        return all.filter { !$0.isMain } + all.filter(\.isMain)
    }

    /// The folder of a file, from the workspace folder it is in. Reads no disk,
    /// so a view can ask for it.
    func folderLabel(for url: URL) -> String {
        let parent = Self.withoutPrivate(url.deletingLastPathComponent().path)
        let owner = folders
            .map { (title: $0.title, path: Self.withoutPrivate($0.path)) }
            .filter { parent == $0.path || parent.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
        guard let owner else { return WorkspacePathPresentation.abbreviatePath(parent) }
        return Self.folderLabel(root: owner.title, relativePath: String(parent.dropFirst(owner.path.count + 1)))
    }

    /// "/private/tmp" and "/tmp" are one folder. Foundation makes them equal
    /// only while the file exists, and asks the disk for it.
    private static func withoutPrivate(_ path: String) -> String {
        ["/private/tmp/", "/private/var/"].contains(where: path.hasPrefix)
            ? String(path.dropFirst("/private".count)) : path
    }

    static func folderLabel(root: String, relativePath: String) -> String {
        relativePath.isEmpty ? root : "\(root)/\(relativePath)"
    }
}

struct WorkspaceFilesFolder: Identifiable, Hashable, Sendable {
    let path: String
    let title: String
    let isMain: Bool

    /// The ID the file index gives the same folder.
    var id: String { Self.id(kind: isMain ? .primary : .additional, path: path) }

    static func id(kind: WorkspaceFileRoot.Kind, path: String) -> String { "\(kind.rawValue):\(path)" }

    /// The main folder is part of the workspace and stays.
    var canRemove: Bool { !isMain }
}

/// What a folder is for, in the line under its name.
enum WorkspaceFilesFolderRole: Equatable {
    case savesTaskFiles
    case readAndWrite
    case readOnlyInTask
    case notFound

    init(folder: WorkspaceFilesFolder, isFound: Bool, isReadOnly: Bool) {
        if !isFound {
            self = .notFound
        } else if isReadOnly {
            self = .readOnlyInTask
        } else {
            self = folder.isMain ? .savesTaskFiles : .readAndWrite
        }
    }

    var text: String {
        switch self {
        case .savesTaskFiles: "Where tasks save their files"
        case .readAndWrite: "Read and write"
        case .readOnlyInTask: "Read only in this task"
        case .notFound: "Not found on this Mac"
        }
    }
}

/// The settings of the file tree. It shares the one the old Files shelf has.
struct WorkspaceFilesPreferences {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var showsHiddenFiles: Bool {
        get { defaults.bool(forKey: AppStorageKeys.markdownShelfShowHiddenPaths) }
        nonmutating set { defaults.set(newValue, forKey: AppStorageKeys.markdownShelfShowHiddenPaths) }
    }
}
