import Foundation

struct ShelfGeneratedFileDestinationMetadata: Equatable {
    let title: String
    let compactTitle: String
    let systemImage: String
}

struct ShelfDescriptor: Equatable {
    let id: ShelfID
    let title: String
    let systemImage: String
    let isPackAddressable: Bool
    let generatedFileDestination: ShelfGeneratedFileDestinationMetadata?
}
