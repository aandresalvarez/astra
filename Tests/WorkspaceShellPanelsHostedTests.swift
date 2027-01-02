import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ASTRA

/// The panels at the right side in a real window.
@Suite("Panels of the workspace shell in a window", .serialized)
@MainActor
struct WorkspaceShellPanelsHostedTests {
    @Test("A panel that opens tells the page its free width and does not make it again")
    func panelKeepsThePage() async throws {
        let scene = PanelScene()
        let window = try PanelWindow(scene, width: 1_400)
        defer { window.close() }

        #expect(await window.turn { scene.widths.last?.total == 0 })
        scene.request.wantsDetails = true
        #expect(await window.turn { scene.widths.last?.total == 264 })
        scene.request.wantsShelf = true
        #expect(await window.turn { scene.widths.last == WorkspaceSidePanelWidths(details: 264, shelf: 500) })
        scene.isWide = true
        // All of the sheet, which leaves the green edge of the window free.
        #expect(await window.turn { scene.shelfWidth == 1_400 - WorkspaceFrameLayout.edge })
        // The page under a wide shelf stays as it was.
        #expect(scene.widths.last == WorkspaceSidePanelWidths(details: 264, shelf: 500))
        scene.isWide = false
        scene.request.wantsShelf = false
        #expect(await window.turn { scene.widths.last?.total == 264 })
        #expect(scene.pageAppearances == 1)
    }

    @Test("A page behind the details is not on screen for the composer")
    func shownPage() async throws {
        let page = ShelfBrowserSession(registry: ShelfBrowserBridgeRegistry(), pageProfiles: BrowserPageProfiles())
        defer { page.teardown() }
        let scene = PanelScene()
        scene.pages = WorkspacePageContext(
            store: WorkspacePageStore(), owner: .ephemeral(UUID()), shownPage: page, show: { _ in }
        )
        scene.request.wantsShelf = true
        let window = try PanelWindow(scene, width: 800)
        defer { window.close() }

        #expect(await window.turn { scene.shownPage == page.bridgeSessionID })
        // There is room for one panel, and the details came last.
        scene.request.lastOpened = .details
        scene.request.wantsDetails = true
        #expect(await window.turn { scene.widths.last?.showsShelf == false && scene.shownPage == nil })
        scene.request.wantsDetails = false
        #expect(await window.turn { scene.shownPage == page.bridgeSessionID })
    }

    @Test("The shortcut of the shelf shows it and hides it")
    func shortcut() async throws {
        let scene = PanelScene()
        let window = try PanelWindow(scene, width: 1_400)
        defer { window.close() }

        #expect(await window.turn { !scene.widths.isEmpty })
        for isShown in [true, false, true] {
            // The button moves between the row and the strip, which takes a turn.
            // Until then the one that leaves can take the shortcut, and it does
            // what was done before.
            #expect(await window.turn {
                window.takesShelfShortcut() && scene.request.wantsShelf == isShown
            })
            #expect(await window.turn { (scene.widths.last?.showsShelf ?? false) == isShown })
        }
    }
}

@MainActor
private final class PanelScene: ObservableObject {
    @Published var request = WorkspaceSidePanelRequest()
    @Published var isWide = false
    let store: WorkspaceShelfWidthStore = {
        let store = WorkspaceShelfWidthStore(defaults: InMemoryDefaults())
        store.setWidth(500)
        return store
    }()
    /// What the page read, in order.
    var widths: [WorkspaceSidePanelWidths] = []
    var pageAppearances = 0
    var shelfWidth: CGFloat = 0
    var pages: WorkspacePageContext?
    /// What the page learned from `workspacePages` last.
    var shownPage: UUID?
}

private struct PanelSceneView: View {
    @ObservedObject var scene: PanelScene

    var body: some View {
        WorkspaceShellPanels(
            request: scene.request, isShelfWide: scene.isWide, shelfWidth: scene.store,
            onShowShelf: { scene.request.wantsShelf = true },
            header: { _ in PanelHeader() }
        ) {
            PanelPage(scene: scene)
        } details: {
            Color.clear
        } shelf: {
            VStack(spacing: 0) {
                WorkspaceShelfStrip(
                    items: [WorkspaceShelfTabItem(tab: .files, title: "Files", symbolName: "folder", help: "Files")],
                    selected: .files, isWide: scene.isWide, isTaskOpen: true,
                    actions: WorkspaceShelfStripActions(
                        select: { _ in }, close: { _ in }, closeOthers: { _ in }, newTab: {}, showInBrowser: { _ in },
                        reload: { _ in }, toggleWide: { scene.isWide.toggle() }, hide: { scene.request.wantsShelf = false }
                    )
                )
                Color.clear
            }
            .background {
                GeometryReader { proxy in
                    Color.clear.onChange(of: proxy.size.width, initial: true) { scene.shelfWidth = $1 }
                }
            }
        }
        .environment(\.workspacePages, scene.pages)
    }
}

private struct PanelHeader: View, Equatable {
    var body: some View { WorkspaceShellTrailingSlot().frame(maxWidth: .infinity, minHeight: 52, alignment: .trailing) }
}

private struct PanelPage: View {
    let scene: PanelScene
    @Environment(\.workspaceSidePanelWidths) private var widths
    @Environment(\.workspacePages) private var pages

    var body: some View {
        Color.clear
            .onChange(of: pages?.shownPage?.bridgeSessionID, initial: true) { scene.shownPage = $1 }
            .onAppear { scene.pageAppearances += 1 }
            .onChange(of: widths, initial: true) { scene.widths.append($1) }
    }
}

@MainActor
private final class PanelWindow {
    private let window: NSWindow
    private let shortcut: NSEvent

    init(_ scene: PanelScene, width: CGFloat) throws {
        window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PanelSceneView(scene: scene).frame(width: width, height: 400))
        window.orderBack(nil)
        shortcut = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "i",
            charactersIgnoringModifiers: "i", isARepeat: false, keyCode: 34
        ))
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    /// Whether a button had the shortcut, and did its work.
    func takesShelfShortcut() -> Bool { window.performKeyEquivalent(with: shortcut) }

    /// Lets the window work until `isDone`, for a limited number of turns.
    func turn(until isDone: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if isDone() { return true }
            turnRunLoop()
            await Task.yield()
        }
        return isDone()
    }

    private func turnRunLoop() { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
}
