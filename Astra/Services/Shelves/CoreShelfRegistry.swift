import Foundation

enum CoreShelfRegistry {
    static let allDescriptors: [ShelfDescriptor] = [
        ShelfDescriptor(
            id: .plan,
            title: "Plan",
            systemImage: "list.bullet.rectangle",
            isPackAddressable: true,
            generatedFileDestination: nil
        ),
        ShelfDescriptor(
            id: .files,
            title: "Files",
            systemImage: "doc.text",
            isPackAddressable: true,
            generatedFileDestination: ShelfGeneratedFileDestinationMetadata(
                title: "Open in Files Shelf",
                compactTitle: "Files",
                systemImage: "doc.text"
            )
        ),
        ShelfDescriptor(
            id: .browser,
            title: "Browser",
            systemImage: "globe",
            isPackAddressable: true,
            generatedFileDestination: ShelfGeneratedFileDestinationMetadata(
                title: "Open in Browser Shelf",
                compactTitle: "Browser",
                systemImage: "globe"
            )
        ),
        ShelfDescriptor(
            id: .query,
            title: "Query",
            systemImage: "cylinder.split.1x2",
            isPackAddressable: true,
            generatedFileDestination: ShelfGeneratedFileDestinationMetadata(
                title: "Open in Query Shelf",
                compactTitle: "Query",
                systemImage: "cylinder.split.1x2"
            )
        ),
        ShelfDescriptor(
            id: .appPreview,
            title: "Live preview",
            systemImage: "apps.iphone",
            isPackAddressable: false,
            generatedFileDestination: nil
        )
    ]

    private static let descriptorsByID = Dictionary(uniqueKeysWithValues: allDescriptors.map { ($0.id, $0) })

    static func descriptor(for id: ShelfID) -> ShelfDescriptor? {
        descriptorsByID[id]
    }

    static func requiredDescriptor(for id: ShelfID) -> ShelfDescriptor {
        guard let descriptor = descriptor(for: id) else {
            preconditionFailure("CoreShelfRegistry is missing a descriptor for shelf '\(id.rawValue)'")
        }
        return descriptor
    }

    static func shelfID(forStableID stableID: String) -> ShelfID? {
        let trimmed = stableID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = ShelfID(rawValue: trimmed) {
            return exact
        }

        let value = trimmed.lowercased()
        if let normalized = ShelfID(rawValue: value) {
            return normalized
        }
        if value == "app-preview" || value == "apppreview" {
            return .appPreview
        }
        return nil
    }

    static func descriptor(forStableID stableID: String) -> ShelfDescriptor? {
        guard let shelfID = shelfID(forStableID: stableID) else { return nil }
        return descriptor(for: shelfID)
    }
}
