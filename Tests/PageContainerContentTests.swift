import AppKit
import Observation
import SwiftUI
import Testing
@testable import ASTRA

/// A page asks first whether its model is still there, and then reads it. That
/// holds only while the page itself builds what is in its containers: SwiftUI
/// runs a closure that a container kept again without the page around it, and a
/// removed model ends the app when it is read.
@Suite("Content of page containers", .serialized)
@MainActor
struct PageContainerContentTests {
    enum Container: String, CaseIterable {
        case page, pageHeader, pageCard, part, formRow, routineTitle, detailsGroup, detailsAccessory, capabilityTitle
    }

    /// Stands for a model: a change tells the views that read it, and whether
    /// it is gone tells nobody, as with SwiftData.
    @Observable
    final class Model {
        var text = "Before"
        @ObservationIgnored var isGone = false
        @ObservationIgnored var reads = 0
        @ObservationIgnored var readsAfterItWasGone = 0

        func read() -> String {
            reads += 1
            if isGone { readsAfterItWasGone += 1 }
            return text
        }
    }

    private struct Page: View {
        let model: Model
        let container: Container

        var body: some View {
            if model.isGone { Color.clear } else { content }
        }

        @ViewBuilder
        private var content: some View {
            switch container {
            case .page: WorkspacePage { Text(model.read()) }
            case .pageHeader: WorkspacePageHeader(title: "Title") { Text(model.read()) }
            case .pageCard: WorkspacePageCard { Text(model.read()) }
            case .part: CapabilityPart("Title") { Text(model.read()) }
            case .formRow: CapabilityFormRow("Title") { Text(model.read()) }
            case .routineTitle: RoutineTitle(name: "Title", line: "") { Text(model.read()) }
            case .detailsGroup: TaskDetailsGroup(title: "Title") { Text(model.read()) }
            case .detailsAccessory:
                TaskDetailsGroup(title: "Title", accessory: { Text(model.read()) }, content: { EmptyView() })
            case .capabilityTitle:
                CapabilityPageTitle(
                    mark: CapabilityMark(capabilityID: "example", name: "Example", symbolName: "gear"),
                    size: 44, title: "Title", detail: ""
                ) { Text(model.read()) }
            }
        }
    }

    @Test("Nothing reads a model that is gone", arguments: Container.allCases)
    func gone(_ container: Container) {
        let model = Model()
        let host = NSHostingView(rootView: Page(model: model, container: container))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        host.layoutSubtreeIfNeeded()
        #expect(model.reads > 0)
        model.isGone = true
        model.text = "After"
        for _ in 0..<20 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            host.layoutSubtreeIfNeeded()
        }
        #expect(model.readsAfterItWasGone == 0)
    }
}
