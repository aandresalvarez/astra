import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

// Where the page meets the services: what it reads from the list of all
// capabilities, and the calls behind its switches. Everything else on the page
// works with its own values.

@MainActor
extension WorkspaceCapabilityLibrary {
    init(_ directory: CapabilityDirectory?) {
        // Nothing can be turned on from a capability whose files are gone.
        self.init(entries: (directory?.entries ?? []).filter { $0.isYours && $0.isInstalled }.map { entry in
            Entry(
                id: entry.id,
                name: WorkspaceActiveCapabilities.displayName(entry.name),
                symbolName: entry.symbolName,
                detail: AllCapabilitiesContent.summary(of: entry),
                includes: CapabilityPackageResourceSummary(package: entry.package).contentSummary(separator: ", "),
                takesConnections: entry.takesConnections,
                connections: entry.connections.map {
                    Connection(id: $0.id, name: $0.name, address: $0.address, workspaces: $0.onIn.map(\.nameInSentence))
                }
            )
        })
    }
}

extension WorkspaceCapabilityWriter {
    static func saving(in context: ModelContext) -> WorkspaceCapabilityWriter {
        let service = CapabilityCatalogActionService()
        return WorkspaceCapabilityWriter(
            setConnection: { try service.setConnection($0, on: $1, of: $2, in: $3, modelContext: context) },
            setCapability: { try service.setCapability($0, on: $1, in: $2, modelContext: context) },
            setOwn: { try service.setOwn($0, id: $1, on: $2, in: $3, modelContext: context) },
            makeDefault: { try service.makeDefaultConnection($0, of: $1, in: $2, modelContext: context) },
            setProjects: {
                try service.setWorkspaceSettings(
                    CapabilityWorkspaceSettings(projects: $0), of: $1, package: $2, in: $3, modelContext: context
                )
            },
            update: { try service.update($0, modelContext: context) }
        )
    }
}
