import Foundation
import SwiftUI
import Testing
@testable import ASTRA

/// The time in which the workspace bar gets its names: the column passes through
/// widths, and SwiftUI repeats values, that are not a wish to make it narrow.
/// `WorkspaceShellSidebarTests` has what the person decides.
@MainActor
@Suite("SidebarPresentationModel")
struct SidebarPresentationModelTests {
    private static let minimum = SidebarColumnWidths.wideBar.minimum

    private final class TestMonotonicClock {
        var now = ContinuousClock().now

        func advance(by duration: Duration) {
            now = now.advanced(by: duration)
        }
    }

    /// A narrow bar in a window with room for names.
    private func makeNarrowBar(clock: TestMonotonicClock = TestMonotonicClock()) -> SidebarPresentationModel {
        let model = SidebarPresentationModel(
            defaults: InMemoryDefaults(["workspaceBarShowsNames": false]),
            monotonicNow: { clock.now }
        )
        model.setResponsiveWidth(1_400)
        return model
    }

    private func waitUntil(
        timeout: Duration,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("Opening a right panel in a small window takes the names away, and closing it gives them back")
    func rightPanelDoesNotChangeTheIntent() {
        let model = SidebarPresentationModel(defaults: InMemoryDefaults())
        model.setResponsiveWidth(1_000)
        #expect(!model.isBarNarrow)

        model.setHasRightSidePanel(true)
        #expect(model.isBarNarrow)
        #expect(model.showsBarNames)

        model.setHasRightSidePanel(false)
        #expect(!model.isBarNarrow)
    }

    @Test("Compressed-collapse proposals are ignored during the open settle window")
    func compressedCollapseSuppressedWhileSettling() {
        let model = makeNarrowBar()

        model.toggle()
        #expect(!model.isBarNarrow)
        #expect(model.isSettling)

        // May be stale during a reveal, so it does not end the settle window.
        model.noteColumnWidth(280)
        #expect(model.isSettling)

        model.proposeCompressedCollapse()
        #expect(!model.isBarNarrow)
        #expect(model.showsBarNames)
    }

    @Test("Readable AppKit split width completes the reveal settle window")
    func readableSplitSubviewWidthCompletesSettling() {
        let model = makeNarrowBar()
        model.toggle()

        model.noteReadableSplitSubviewWidth(Self.minimum - 1)
        #expect(model.isSettling)

        model.noteReadableSplitSubviewWidth(Self.minimum)
        #expect(!model.isSettling)
    }

    @Test("An expired monotonic deadline recovers when the AppKit width probe and watchdog are missed")
    func revealSettleDeadlineRecoversWithoutProbeOrWatchdog() {
        let clock = TestMonotonicClock()
        let model = makeNarrowBar(clock: clock)
        model.toggle()
        model.noteColumnWidth(280)
        #expect(model.isSettling)

        // Do not yield to or wait for the watchdog task. Advancing the injected
        // monotonic clock simulates delayed timer delivery; the next relevant
        // event must reconcile the authoritative deadline itself.
        clock.advance(by: .seconds(1))
        model.proposeCompressedCollapse()
        #expect(model.isBarNarrow)
        #expect(!model.isSettling)
    }

    @Test("A previous reveal deadline cannot expire a newer settle window")
    func renewedRevealUsesItsOwnDeadline() {
        let clock = TestMonotonicClock()
        let model = makeNarrowBar(clock: clock)

        model.toggle() // reveal 1
        clock.advance(by: .milliseconds(300))
        model.toggle() // hide and retire reveal 1
        model.toggle() // reveal 2 with a later deadline
        model.noteColumnWidth(280)

        clock.advance(by: .milliseconds(200)) // past reveal 1, before reveal 2
        model.proposeCompressedCollapse()
        #expect(model.isSettling)
        #expect(!model.isBarNarrow)

        clock.advance(by: .milliseconds(300))
        model.proposeCompressedCollapse()
        #expect(!model.isSettling)
        #expect(model.isBarNarrow)
    }

    @Test("A split-view collapse echo is ignored while a reveal settles, also after a stale readable width")
    func externalCollapseEchoIgnoredDuringSettle() {
        let model = makeNarrowBar()
        model.toggle()

        for width in [nil, Self.minimum] as [CGFloat?] {
            if let width { model.noteColumnWidth(width) }
            model.columnVisibilityBinding().wrappedValue = .detailOnly
            #expect(!model.isBarNarrow)
            #expect(model.showsBarNames)
            #expect(model.isSettling)
        }
    }

    @Test("A collapse from outside is accepted after the settle deadline without watchdog delivery")
    func externalCollapseReconcilesExpiredDeadline() {
        let clock = TestMonotonicClock()
        let model = makeNarrowBar(clock: clock)
        model.toggle()
        #expect(model.isSettling)
        clock.advance(by: .seconds(1))

        model.columnVisibilityBinding().wrappedValue = .detailOnly

        #expect(!model.isSettling)
        #expect(!model.showsBarNames)
        #expect(model.isBarNarrow)
    }

    @Test("AppKit guard ignores delayed narrow reveal frames until readability is confirmed")
    func appKitGuardWaitsForReadableRevealFrame() async {
        var readableWidths: [CGFloat] = []
        var collapseCount = 0
        let coordinator = SidebarSplitViewGuard.Coordinator(
            minimumExpandedWidth: Self.minimum,
            isRevealInProgress: true,
            onReadableWidth: { readableWidths.append($0) },
            onCollapse: { collapseCount += 1 }
        )

        coordinator.isRevealInProgress = false
        coordinator.handleObservedSidebarWidth(120)
        await Task.yield()
        #expect(collapseCount == 0)

        coordinator.handleObservedSidebarWidth(Self.minimum)
        #expect(readableWidths == [Self.minimum])
        coordinator.handleObservedSidebarWidth(120)
        let collapsed = await waitUntil(timeout: .seconds(1)) { collapseCount == 1 }
        #expect(collapsed)
    }

    @Test("Only a real width below the one of the names is a squeeze, and never while the names come")
    func squeezedWidths() {
        func isSqueezed(_ width: CGFloat, isRevealInProgress: Bool = false) -> Bool {
            SidebarColumnLayout.shouldCollapseVisibleSplitWidth(
                width, minimumExpandedWidth: Self.minimum, isRevealInProgress: isRevealInProgress
            )
        }
        #expect(isSqueezed(Self.minimum - 1))
        #expect(!isSqueezed(Self.minimum - 1, isRevealInProgress: true))
        for width in [Self.minimum, 0, .infinity, .nan] { #expect(!isSqueezed(width), "\(width)") }

        func isReadable(_ width: CGFloat) -> Bool {
            SidebarColumnLayout.shouldCompleteSidebarReveal(width: width, minimumExpandedWidth: Self.minimum)
        }
        #expect(isReadable(Self.minimum))
        for width in [Self.minimum - 1, 0, .infinity, .nan] { #expect(!isReadable(width), "\(width)") }
    }

    @Test("The remembered width stays in the range of a wide bar")
    func rememberedWidthIsClamped() throws {
        let model = SidebarPresentationModel(defaults: InMemoryDefaults())
        model.setResponsiveWidth(1_400)
        model.noteColumnWidthRequestHandled(try #require(model.columnWidthRequest))

        model.noteColumnWidth(330)
        #expect(model.barWidth == 330)
        model.noteColumnWidth(500)
        #expect(model.barWidth == SidebarColumnWidths.wideBar.maximum)
    }
}
