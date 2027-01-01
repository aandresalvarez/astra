import Testing
import ASTRAPersistence
import ASTRACore
import ASTRAModels
@testable import ASTRA

@Suite("Core shelf registry")
struct ShelfRegistryTests {
    @Test("Core registry contains existing shelf IDs")
    func coreRegistryContainsExistingShelfIDs() throws {
        let descriptors = CoreShelfRegistry.allDescriptors

        #expect(descriptors.map(\.id) == [.plan, .files, .browser, .query, .appPreview])
        #expect(Set(descriptors.map(\.id)).count == descriptors.count)

        for id in ShelfID.allCases {
            let descriptor = try #require(CoreShelfRegistry.descriptor(for: id))
            #expect(descriptor.id == id)
        }
    }

    @Test("Core shelf descriptors have their names, symbols and places in a pack")
    func coreShelfDescriptorsDescribeTheirShelves() throws {
        let expectations: [(ShelfID, String, String, Bool)] = [
            (.plan, "Plan", "list.bullet.rectangle", true),
            (.files, "Files", "doc.text", true),
            (.browser, "Browser", "globe", true),
            (.query, "Query", "cylinder.split.1x2", true),
            (.appPreview, "Live preview", "apps.iphone", false)
        ]

        for (id, title, systemImage, isPackAddressable) in expectations {
            let descriptor = try #require(CoreShelfRegistry.descriptor(for: id))
            #expect(descriptor.title == title)
            #expect(descriptor.systemImage == systemImage)
            #expect(descriptor.isPackAddressable == isPackAddressable)
        }
    }

    @Test("Generated-file destinations are registered for routable shelves")
    func generatedFileDestinationsAreRegisteredForRoutableShelves() {
        let routableDestinations: [(TaskGeneratedFileShelfDestination, ShelfID, String)] = [
            (.browser, .browser, "Open in Browser Shelf"),
            (.files, .files, "Open in Files Shelf"),
            (.query, .query, "Open in Query Shelf")
        ]

        for (destination, shelfID, title) in routableDestinations {
            let descriptor = CoreShelfRegistry.requiredDescriptor(for: shelfID)
            #expect(descriptor.generatedFileDestination?.title == title)
            #expect(destination.shelfID == shelfID)
            #expect(destination.title == title)
        }

        #expect(TaskGeneratedFileShelfDestination(shelfID: .plan) == nil)
        #expect(TaskGeneratedFileShelfDestination(shelfID: .appPreview) == nil)
    }

    @Test("Workspace canvas item maps to shelf ID")
    func workspaceCanvasItemMapsToShelfID() {
        #expect(WorkspaceCanvasItem.plan.shelfID == .plan)
        #expect(WorkspaceCanvasItem.markdown.shelfID == .files)
        #expect(WorkspaceCanvasItem.browser.shelfID == .browser)
        #expect(WorkspaceCanvasItem.query.shelfID == .query)
        #expect(WorkspaceCanvasItem.appPreview.shelfID == .appPreview)

        #expect(ShelfID.plan.workspaceCanvasItem == .plan)
        #expect(ShelfID.files.workspaceCanvasItem == .markdown)
        #expect(ShelfID.browser.workspaceCanvasItem == .browser)
        #expect(ShelfID.query.workspaceCanvasItem == .query)
        #expect(ShelfID.appPreview.workspaceCanvasItem == .appPreview)
    }

    @Test("Core registry resolves stable shelf IDs")
    func coreRegistryResolvesStableShelfIDs() {
        let expectations: [(String, ShelfID)] = [
            ("plan", .plan),
            (" files ", .files),
            ("BROWSER", .browser),
            ("query", .query),
            ("app-preview", .appPreview),
            ("appPreview", .appPreview),
            ("AppPreview", .appPreview),
            ("APPPREVIEW", .appPreview)
        ]

        for (stableID, shelfID) in expectations {
            #expect(CoreShelfRegistry.shelfID(forStableID: stableID) == shelfID)
            #expect(CoreShelfRegistry.descriptor(forStableID: stableID)?.id == shelfID)
        }
    }
}
