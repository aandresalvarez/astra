import Foundation
import ASTRAModels

struct WorkspaceAppPackageDependencyMapping: Identifiable, Equatable, Sendable {
    var id: String { requirement.id }
    var requirement: WorkspaceAppPackageContractRequirement
    var familyName: String
    var selectedImplementation: WorkspaceAppContractImplementation?
    var candidateImplementations: [WorkspaceAppContractImplementation]

    var isRequired: Bool {
        !requirement.optional
    }

    var isMapped: Bool {
        selectedImplementation != nil || requirement.optional
    }

    var statusLabel: String {
        if let selectedImplementation {
            return "Mapped to \(selectedImplementation.provider)"
        }
        return requirement.optional ? "Optional missing" : "Needs mapping"
    }

    var operationSummary: String {
        requirement.operations.joined(separator: ", ")
    }
}

struct WorkspaceAppPackageTrustSummary: Equatable, Sendable {
    var signerIdentity: String
    var trustSource: String
    var revocationStatus: String
    var signatureValidationResult: String
    var packageDigest: String

    var statusLabel: String {
        if signatureValidationResult == "valid" {
            return revocationStatus.isEmpty ? "Valid" : "Valid, \(revocationStatus)"
        }
        if signatureValidationResult.isEmpty {
            return revocationStatus.isEmpty ? "Declared" : "Declared, \(revocationStatus)"
        }
        return signatureValidationResult.capitalized
    }
}

struct WorkspaceAppPackageImportReview: Identifiable, Equatable, Sendable {
    var id = UUID()
    var packageURL: URL
    var report: WorkspaceAppPackageValidationReport
    var dependencyMappings: [WorkspaceAppPackageDependencyMapping]

    init(
        id: UUID = UUID(),
        packageURL: URL,
        report: WorkspaceAppPackageValidationReport,
        registry: WorkspaceAppContractRegistry = WorkspaceAppContractRegistry()
    ) {
        self.id = id
        self.packageURL = packageURL
        self.report = report
        let effectiveRegistry = registry.including(packageImplementations: report.package?.implementationDescriptors ?? [])
        self.dependencyMappings = Self.buildDependencyMappings(
            requirements: report.package?.requiredContracts ?? [],
            registry: effectiveRegistry
        )
    }

    var packageName: String {
        report.package?.appName ?? report.manifest?.app.name ?? packageURL.lastPathComponent
    }

    var packageID: String {
        report.package?.packageID ?? "Unknown package"
    }

    var version: String {
        report.package?.version ?? "Unknown version"
    }

    var minimumASTRAVersion: String {
        report.package?.minimumASTRAVersion ?? "Unknown"
    }

    var permissionMode: WorkspaceAppPermissionMode {
        report.manifest?.permissions.defaultMode ?? .readOnly
    }

    var requiredDependencies: [WorkspaceAppPackageContractRequirement] {
        dependencyMappings.filter(\.isRequired).map(\.requirement)
    }

    var optionalDependencies: [WorkspaceAppPackageContractRequirement] {
        dependencyMappings.filter { !$0.isRequired }.map(\.requirement)
    }

    var storageTables: [WorkspaceAppStorageTable] {
        report.manifest?.storage?.tables ?? []
    }

    var automationCount: Int {
        report.manifest?.automations.count ?? 0
    }

    var trustSummary: WorkspaceAppPackageTrustSummary? {
        guard let metadata = report.package?.trustMetadata else { return nil }
        return WorkspaceAppPackageTrustSummary(
            signerIdentity: normalized(metadata.signerIdentity, fallback: "Unknown signer"),
            trustSource: normalized(metadata.trustSource, fallback: "Package metadata"),
            revocationStatus: normalized(metadata.revocationStatus, fallback: ""),
            signatureValidationResult: normalized(metadata.signatureValidationResult, fallback: ""),
            packageDigest: normalized(metadata.packageDigest, fallback: "Not declared")
        )
    }

    var canInstall: Bool {
        report.canInstall
    }

    var hasUnresolvedRequiredDependencies: Bool {
        dependencyMappings.contains { $0.isRequired && !$0.isMapped }
    }

    private static func buildDependencyMappings(
        requirements: [WorkspaceAppPackageContractRequirement],
        registry: WorkspaceAppContractRegistry
    ) -> [WorkspaceAppPackageDependencyMapping] {
        requirements.map { requirement in
            let workspaceRequirement = WorkspaceAppRequirement(
                id: requirement.id,
                contract: requirement.contract,
                minVersion: requirement.minVersion,
                operations: requirement.operations,
                providerHint: requirement.providerHint,
                providerRequired: requirement.providerRequired,
                optional: requirement.optional
            )
            let resolution = registry.resolve(workspaceRequirement)
            return WorkspaceAppPackageDependencyMapping(
                requirement: requirement,
                familyName: registry.family(id: requirement.contract)?.displayName ?? requirement.contract,
                selectedImplementation: resolution.selectedImplementation,
                candidateImplementations: resolution.implementations
            )
        }
    }

    private func normalized(_ value: String?, fallback: String) -> String {
        let normalizedValue = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return normalizedValue.isEmpty ? fallback : normalizedValue
    }
}

enum WorkspaceAppPackageImportReviewer {
    static func review(
        packageURL: URL,
        service: WorkspaceAppPackageService = WorkspaceAppPackageService(),
        registry: WorkspaceAppContractRegistry = WorkspaceAppContractRegistry()
    ) -> WorkspaceAppPackageImportReview {
        WorkspaceAppPackageImportReview(
            packageURL: packageURL,
            report: service.validatePackage(at: packageURL),
            registry: registry
        )
    }

    /// Builds the review away from the main actor. Validation reads, hashes and scans every file
    /// in the package and can take seconds on a large one, so the import sheet calls this from a view task
    /// and shows a placeholder until it returns. `build` is injectable only for tests.
    static func reviewOffMain(
        packageURL: URL,
        build: @escaping @Sendable (URL) -> WorkspaceAppPackageImportReview = { review(packageURL: $0) }
    ) async -> WorkspaceAppPackageImportReview {
        await WorkspaceAppPackageOffMainWork.run { build(packageURL) }
    }

    /// Re-validates the package away from the main actor right before install, so the main actor
    /// only does the model inserts in `WorkspaceAppPackageService.importPackage(at:validatedBy:…)`.
    static func validateOffMain(
        packageURL: URL,
        validate: @escaping @Sendable (URL) -> WorkspaceAppPackageValidationReport = {
            WorkspaceAppPackageService().validatePackage(at: $0)
        }
    ) async -> WorkspaceAppPackageValidationReport {
        await WorkspaceAppPackageOffMainWork.run { validate(packageURL) }
    }
}

/// Runs package file work (validation, checksums, JSONL scans, library discovery) on a detached
/// background task. Package screens must never run that work on the main actor or inside `body`.
/// Cancelling the caller cancels the worker, so work that checks `Task.isCancelled` (library
/// discovery, between packages) stops early. A single package's validation always runs to the end:
/// a partial report must never reach install.
enum WorkspaceAppPackageOffMainWork {
    static func run<Result: Sendable>(
        _ work: @escaping @Sendable () -> Result
    ) async -> Result {
        let worker = Task.detached(priority: .userInitiated, operation: work)
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
