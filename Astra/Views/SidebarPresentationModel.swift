import SwiftUI

/// The single owner of the width of the workspace bar.
///
/// The bar never hides. It is wide, with the names of the workspaces, or narrow,
/// with only their tiles. One durable intent decides, `showsBarNames`, together
/// with "the window is too narrow". Width probes, the layout observer and the
/// AppKit split guard only *propose* changes; this type is the sole place that
/// resolves them, so a measurement or a timer can never undo the toggle.
@MainActor
final class SidebarPresentationModel: ObservableObject {
    /// Whether the workspace bar shows only its tiles.
    @Published private(set) var isBarNarrow: Bool

    /// A width the column must take once. SwiftUI gives a column that grows its
    /// minimum width, not the one the person had chosen.
    @Published private(set) var columnWidthRequest: SidebarColumnWidthRequest?

    /// True while the bar gets its names. The column passes through widths then
    /// that are not a wish to make it narrow.
    @Published private(set) var isSettling = false

    // Inputs, pushed in by ContentView. The model never reads the SwiftUI
    // environment directly so its logic stays pure and unit-testable.
    private var responsiveWidth: CGFloat = 0
    private var hasRightSidePanel = false

    /// Names asked for in a window without room for them. Not remembered, and
    /// gone once the window is wide enough.
    private var showsNamesWithoutRoom = false

    /// The durable intent. Persisted via `UserDefaults` directly — deliberately
    /// not a SwiftUI AppStorage property, to keep the audited direct-AppStorage
    /// count flat — defaulting to names on first run.
    private(set) var showsBarNames: Bool

    /// The width of the wide bar. Not updated while a request is on its way:
    /// the column passes through its minimum width first.
    private(set) var barWidth: CGFloat

    /// A column on its way from narrow to wide is not one that someone squeezed.
    private var hasBarReachedNames = false
    private var lastRequestID = 0

    private let defaults: UserDefaults
    private static let barNamesDefaultsKey = "workspaceBarShowsNames"
    private static let barWidthDefaultsKey = "workspaceBarWidth"

    /// Authoritative end of the settle window. The watchdog below is only an
    /// eager UI refresh; every event path that makes a decision based on
    /// `isSettling` first reconciles this monotonic deadline. A delayed or
    /// dropped timer therefore cannot leave collapse handling disabled.
    private var settleDeadline: ContinuousClock.Instant?
    private let monotonicNow: @MainActor () -> ContinuousClock.Instant
    private var settleTask: Task<Void, Never>?
    /// When the column must have its names at the latest. AppKit reports it
    /// earlier in most cases.
    static let settleNanoseconds: UInt64 = 450_000_000

    init(
        defaults: UserDefaults = .standard,
        monotonicNow: @escaping @MainActor () -> ContinuousClock.Instant = {
            ContinuousClock().now
        }
    ) {
        self.defaults = defaults
        self.monotonicNow = monotonicNow
        let showsNames = (defaults.object(forKey: Self.barNamesDefaultsKey) as? Bool) ?? true
        showsBarNames = showsNames
        isBarNarrow = !showsNames
        barWidth = SidebarColumnWidths.wideBar.clamped(
            (defaults.object(forKey: Self.barWidthDefaultsKey) as? Double).map { CGFloat($0) }
        )
        if showsNames { requestColumnWidth(barWidth) }
    }

    // MARK: - Derived view state

    /// The widths the column can have now.
    var columnWidths: SidebarColumnWidths {
        isBarNarrow ? .narrowBar : .wideBar
    }

    /// Binding for `NavigationSplitView(columnVisibility:)`. The column is always
    /// there. The menu command "Toggle Sidebar", and a divider that is dragged
    /// closed, write here: both mean the other width.
    func columnVisibilityBinding() -> Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { .all },
            set: { [weak self] newValue in
                guard let self, newValue == .detailOnly else { return }
                reconcileSettleDeadline()
                // During a reveal, SwiftUI can echo a value from before AppKit has
                // expanded the column. That is layout feedback, not a wish.
                guard !isSettling else { return }
                toggle()
            }
        )
    }

    // MARK: - Intent

    private var fitsNames: Bool {
        WorkspaceShellLayout.fitsBarNames(windowWidth: responsiveWidth, hasRightSidePanel: hasRightSidePanel)
    }

    /// Names, or only tiles. In a window without room for names it changes what
    /// shows now and not what the bar remembers.
    func toggle() {
        reconcileSettleDeadline()
        if fitsNames { setShowsNames(!showsBarNames) } else { setShowsNamesWithoutRoom(!showsNamesWithoutRoom) }
    }

    private func setShowsNames(_ showsNames: Bool) {
        guard showsNames != showsBarNames else { return }
        showsBarNames = showsNames
        defaults.set(showsNames, forKey: Self.barNamesDefaultsKey)
        if showsNames { beginSettle() } else { endSettle() }
        resolve()
    }

    private func setShowsNamesWithoutRoom(_ showsNames: Bool) {
        guard showsNames != showsNamesWithoutRoom else { return }
        showsNamesWithoutRoom = showsNames
        resolve()
    }

    // MARK: - Proposals from layout probes

    func setResponsiveWidth(_ width: CGFloat) {
        reconcileSettleDeadline()
        guard width.isFinite, width != responsiveWidth else { return }
        responsiveWidth = width
        resolve()
    }

    func setHasRightSidePanel(_ value: Bool) {
        reconcileSettleDeadline()
        guard value != hasRightSidePanel else { return }
        hasRightSidePanel = value
        resolve()
    }

    /// Live column width from the bar's GeometryReader. It is remembered, and a
    /// column dragged below the width of names loses them.
    func noteColumnWidth(_ width: CGFloat) {
        reconcileSettleDeadline()
        guard width.isFinite, width > 0, !isBarNarrow else { return }
        guard width >= SidebarColumnWidths.wideBar.minimum else {
            proposeCompressedCollapse()
            return
        }
        hasBarReachedNames = true
        let clamped = SidebarColumnWidths.wideBar.clamped(width)
        guard columnWidthRequest == nil, clamped != barWidth else { return }
        barWidth = clamped
        defaults.set(Double(clamped), forKey: Self.barWidthDefaultsKey)
    }

    /// The split view took the requested width, or as much of it as fits.
    func noteColumnWidthRequestHandled(_ request: SidebarColumnWidthRequest) {
        guard columnWidthRequest == request else { return }
        columnWidthRequest = nil
    }

    private func requestColumnWidth(_ width: CGFloat) {
        lastRequestID += 1
        columnWidthRequest = SidebarColumnWidthRequest(id: lastRequestID, width: width)
    }

    /// Live AppKit split-subview width from `SidebarSplitViewGuard`. Unlike the
    /// SwiftUI content width, this reflects the actual split pane becoming
    /// readable, so it is safe to end the settle window.
    func noteReadableSplitSubviewWidth(_ width: CGFloat) {
        reconcileSettleDeadline()
        guard isSettling,
              SidebarColumnLayout.shouldCompleteSidebarReveal(
                  width: width, minimumExpandedWidth: columnWidths.minimum
              ) else {
            return
        }
        endSettle()
    }

    /// The AppKit split guard observed the column squeezed below readable width.
    /// Idempotent with `noteColumnWidth`: both set the same intent, so the two
    /// probes can't race into different states.
    func proposeCompressedCollapse() {
        reconcileSettleDeadline()
        guard !isSettling, !isBarNarrow, hasBarReachedNames else { return }
        // Names shown over a too-narrow window were never remembered.
        if fitsNames { setShowsNames(false) } else { setShowsNamesWithoutRoom(false) }
    }

    // MARK: - Settle window

    private func beginSettle() {
        let deadline = monotonicNow().advanced(
            by: .nanoseconds(Int64(Self.settleNanoseconds))
        )
        settleDeadline = deadline
        isSettling = true
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.settleNanoseconds)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            // The AppKit probe normally ends settling earlier. This watchdog is
            // only an eager refresh. The deadline remains authoritative when
            // timer delivery is delayed or missed.
            reconcileSettleDeadline(expectedDeadline: deadline)
        }
    }

    private func endSettle() {
        settleTask?.cancel()
        settleTask = nil
        settleDeadline = nil
        if isSettling { isSettling = false }
    }

    /// Reconciles the deadline before any event path trusts `isSettling`.
    /// `expectedDeadline` prevents an old cancelled watchdog from clearing a
    /// newer reveal window if cancellation races with task delivery.
    private func reconcileSettleDeadline(
        expectedDeadline: ContinuousClock.Instant? = nil
    ) {
        guard isSettling, let deadline = settleDeadline else { return }
        if let expectedDeadline, expectedDeadline != deadline { return }
        guard monotonicNow() >= deadline else { return }
        endSettle()
    }

    // MARK: - Resolution (the single place `isBarNarrow` is computed)

    private func resolve() {
        if fitsNames { showsNamesWithoutRoom = false }
        let isNarrow = fitsNames ? !showsBarNames : !showsNamesWithoutRoom
        guard isNarrow != isBarNarrow else { return }
        isBarNarrow = isNarrow
        hasBarReachedNames = false
        if isNarrow {
            columnWidthRequest = nil
        } else {
            beginSettle()
            requestColumnWidth(barWidth)
        }
    }
}
