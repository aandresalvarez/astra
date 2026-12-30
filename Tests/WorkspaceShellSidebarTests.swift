import Foundation
import SwiftUI
import Testing
@testable import ASTRA

/// The left column with workspace navigation: the same model decides between a
/// wide and a narrow bar, and keeps today's sidebar as the person left it.
@Suite("Workspace shell sidebar")
@MainActor
struct WorkspaceShellSidebarTests {
    private static let namesKey = "workspaceBarShowsNames"
    private static let sidebarKey = "sidebarUserVisible"

    private final class Clock {
        var now = ContinuousClock().now
        /// Past the time in which a width is only the column on its way.
        func finishAnimation() { now = now.advanced(by: .seconds(5)) }
    }

    private func makeBar(_ defaults: UserDefaults, clock: Clock = Clock()) -> SidebarPresentationModel {
        SidebarPresentationModel(defaults: defaults, usesWorkspaceBar: true, monotonicNow: { clock.now })
    }

    @Test("The toggle makes the bar narrow and wide, and the next window remembers it")
    func toggleIsRemembered() {
        let defaults = InMemoryDefaults()
        let model = makeBar(defaults)
        model.setResponsiveWidth(1_440)
        #expect(!model.isBarNarrow)
        #expect(model.columnWidths == .wideBar)

        model.toggle()
        #expect(model.isBarNarrow)
        #expect(model.columnWidths == .narrowBar)
        #expect(makeBar(defaults).isBarNarrow)

        model.toggle()
        #expect(!model.isBarNarrow)
        #expect(!makeBar(defaults).isBarNarrow)
    }

    @Test("The bar never hides, in any width and with a right panel")
    func neverHides() {
        let model = makeBar(InMemoryDefaults([Self.sidebarKey: false]))
        for width in [1_440, 1_000, 700] as [CGFloat] {
            for hasRightPanel in [false, true] {
                model.setResponsiveWidth(width)
                model.setHasRightSidePanel(hasRightPanel)
                for _ in 0..<2 {
                    #expect(model.columnVisibility == .all)
                    #expect(!model.showsOverlayDrawer)
                    #expect(!model.isSidebarHidden)
                    model.toggle()
                }
            }
        }
    }

    @Test("Each mode keeps its own value: a hidden sidebar comes back hidden")
    func remembersEachModeApart() {
        let defaults = InMemoryDefaults([Self.sidebarKey: false])
        let model = SidebarPresentationModel(defaults: defaults)
        model.setResponsiveWidth(1_440)
        #expect(model.mode == .collapsed)

        model.setUsesWorkspaceBar(true)
        #expect(model.mode == .docked)
        #expect(!model.isBarNarrow)
        model.toggle()
        #expect(model.isBarNarrow)

        model.setUsesWorkspaceBar(false)
        #expect(model.mode == .collapsed)
        #expect(model.columnWidths == .taskSidebar)
        #expect(defaults.object(forKey: Self.sidebarKey) as? Bool == false)

        model.setUsesWorkspaceBar(true)
        #expect(model.isBarNarrow)
    }

    @Test("A window without room shows tiles, and gives the names back when it grows")
    func compressedWindow() {
        let defaults = InMemoryDefaults()
        let model = makeBar(defaults)
        model.setHasRightSidePanel(true)
        model.setResponsiveWidth(1_000)
        #expect(model.isBarNarrow)

        // Names on request, over a window that has no room: for now only.
        model.toggle()
        #expect(!model.isBarNarrow)
        model.toggle()
        #expect(model.isBarNarrow)
        #expect(defaults.object(forKey: Self.namesKey) == nil)

        model.setResponsiveWidth(1_440)
        #expect(!model.isBarNarrow)
    }

    @Test("Names shown for now do not outlive the small window")
    func temporaryNamesEnd() {
        let model = makeBar(InMemoryDefaults([Self.namesKey: false]))
        model.setHasRightSidePanel(true)
        model.setResponsiveWidth(1_000)
        model.toggle()
        #expect(!model.isBarNarrow)
        model.setResponsiveWidth(1_440)
        #expect(model.isBarNarrow)
    }

    @Test("A wide bar comes back with the width the person gave it")
    func remembersWidth() throws {
        let defaults = InMemoryDefaults()
        let model = makeBar(defaults)
        model.setResponsiveWidth(1_440)
        let first = try #require(model.columnWidthRequest)
        // On its way the column passes through other widths. They are no choice.
        model.noteColumnWidth(250)
        #expect(model.barWidth == SidebarColumnWidths.wideBar.ideal)
        model.noteColumnWidthRequestHandled(first)

        model.noteColumnWidth(300)
        model.toggle()
        #expect(model.columnWidthRequest == nil)
        model.toggle()
        #expect(model.columnWidthRequest?.width == 300)
        #expect(makeBar(defaults).barWidth == 300)
    }

    @Test("Squeezing the column makes it narrow, but not while it is still growing")
    func squeezedColumn() throws {
        let clock = Clock()
        let model = makeBar(InMemoryDefaults(), clock: clock)
        model.setResponsiveWidth(1_440)
        model.noteColumnWidthRequestHandled(try #require(model.columnWidthRequest))
        model.toggle()
        model.toggle()
        model.noteColumnWidth(120)
        #expect(!model.isBarNarrow)

        model.noteColumnWidth(280)
        clock.finishAnimation()
        model.noteColumnWidth(200)
        #expect(model.isBarNarrow)
    }

    @Test("The system command Toggle Sidebar works in both directions")
    func systemToggle() {
        let clock = Clock()
        let model = makeBar(InMemoryDefaults(), clock: clock)
        model.setResponsiveWidth(1_440)
        let visibility = model.columnVisibilityBinding()
        for expected in [true, false, true] {
            visibility.wrappedValue = .detailOnly
            #expect(model.isBarNarrow == expected)
            #expect(visibility.wrappedValue == .all)
            clock.finishAnimation()
        }
    }
}
