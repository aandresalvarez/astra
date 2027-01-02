import Foundation
import Testing

/// The same rule as `PluginsSurfaceFitnessTests`, for "All capabilities" and
/// the pages behind it: they change capabilities only through
/// `CapabilityCatalogActionService`.
@Suite("Capability pages change things only through the service")
struct CapabilityPagesServiceRuleTests {
    /// The two files that hold the service. The others get closures.
    private let filesWithTheService: Set<String> = ["CapabilityPageActions.swift", "AllCapabilitiesAdding.swift"]
    private let prefixes = ["AllCapabilities", "CapabilityPage", "CapabilityPieces", "CapabilityFields", "CapabilityRoutes",
                            "CapabilitySwitchRow", "CapabilityGuide", "ConnectionPage", "CapabilityNew", "CapabilityFile"]
    private let forbidden = [
        "CapabilityInstaller(", "CapabilityUninstaller(", "CapabilityPackageCreationService(",
        "CapabilityActivationDisabler(", ".save(package:", "WorkspaceCapabilityActivation.mutate",
        "WorkspaceCapabilityActivation.apply", "WorkspaceCapabilityActivation.bind",
        "WorkspaceCapabilityActivation.unbind", "WorkspaceCapabilityActivation.setConfigValue",
        "WorkspaceCapabilityActivation.updateActivation", "WorkspaceCapabilityActivation.restore",
        "PluginOperations.", "PluginUpdateService.reconcile", "PluginSourceStore(", "PluginSourceFetcher(",
        ".importValidatedPackage(", "coordinator.add(", "coordinator.remove(", "coordinator.refresh("
    ]

    @Test("Only two files hold the service, and none goes around it")
    func changesGoThroughTheService() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Astra/Views/Navigation")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { file in
                file.pathExtension == "swift" && prefixes.contains { file.lastPathComponent.hasPrefix($0) }
            }
        #expect(filesWithTheService.isSubset(of: files.map(\.lastPathComponent)))
        for file in files {
            let name = file.lastPathComponent
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(source.contains("CapabilityCatalogActionService()") == filesWithTheService.contains(name), "\(name)")
            for call in forbidden {
                #expect(!source.contains(call), "\(name) calls \(call) directly; go through CapabilityCatalogActionService")
            }
        }
    }
}
