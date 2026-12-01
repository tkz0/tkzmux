// MainWindowController — the real main window (M2.2).
//
// An `NSSplitViewController` with the sidebar on the left (300 pt,
// min 240, collapsible), the single terminal surface on the right, the 30 pt status strip along the
// bottom and the compact unified toolbar in the title bar. This file is the **assembler**: every
// piece it puts together (sidebar, toolbar, status bar, palette, new-session menu, terminal host)
// was built by its own ticket and knows nothing about the others.
//
// Three things are load-bearing and easy to get wrong:
//
//  1. **Focus.** `TerminalHost.show(_:)` attaches the renderer, but a terminal that is not the
//     window's first responder receives no key events at all — typing would go nowhere. So every
//     path that shows a session also calls `makeFirstResponder` on the terminal view.
//  2. **Sidebar collapse is store state, in both directions.** ⌘B mutates
//     `AppState.sidebarVisible`; the `chrome` observer applies it to the split item. A *drag* of
//     the divider that collapses the sidebar has to travel the other way, so the split view
//     controller reports resizes back into the store behind a re-entrancy guard — otherwise the
//     window and `state.json` drift apart the first time the user drags.
//  3. **Nothing here may touch the real application-support directory.** The window controller
//     never builds a `TerminalViewHost` itself: the host is injected, so a test gets a spy (shared
//     agent brief, hard rule 8). The `init(store:renderContext:)` convenience is the only place
//     that builds the real thing, and `AppDelegate` is its only caller.
//
// Window frame, sidebar width and sidebar visibility live in the store and are persisted by
// `Persistence.StateAutosaver` (M5.1). This class writes no file of its own; it only
// reports what the window is doing back into the store, and applies what the store says.

import AppKit
import AgentBridge
import Foundation
import GitStatus
import Persistence
import TkzCore
import TkzTerminalCore
import TkzTerminalRender
import TkzTerminalView
import os

// MARK: - Split view controller

/// The split view controller, subclassed for one reason: a divider drag that collapses (or
/// re-opens) the sidebar must reach the store. `onSidebarCollapseChanged` fires only when the
/// value actually flips, and the controller sets ``isApplyingStoreState`` while it is applying a
/// store-driven change so the report does not bounce back.
final class MainSplitViewController: NSSplitViewController {
    var onSidebarCollapseChanged: (@MainActor (Bool) -> Void)?
    /// The sidebar's geometry moved. Carries no width on purpose: this fires many times during a
    /// drag and during assembly, always mid-layout. The listener waits for the movement to stop.
    var onSidebarGeometryChanged: (@MainActor () -> Void)?
    var isApplyingStoreState = false

    private var lastReportedCollapse: Bool?

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        guard !isApplyingStoreState, let sidebar = splitViewItems.first else { return }
        let collapsed = sidebar.isCollapsed
        if collapsed != lastReportedCollapse {
            lastReportedCollapse = collapsed
            onSidebarCollapseChanged?(collapsed)
        }
        if !collapsed { onSidebarGeometryChanged?() }
    }

    /// How many times the controller has re-placed the divider. A drag snapping back is exactly
    /// "this went up when nothing about the width changed", so the regression test counts it.
    private(set) var appliedWidthCount = 0

    /// Applies a width decision that came from the store without reporting it back.
    func applyWidth(_ apply: () -> Void) {
        appliedWidthCount += 1
        isApplyingStoreState = true
        apply()
        isApplyingStoreState = false
    }

    /// Applies a collapse decision that came from the store without reporting it back. Returns
    /// whether it actually changed anything — the caller must not re-place the divider otherwise.
    @discardableResult
    func applyCollapsed(_ collapsed: Bool) -> Bool {
        guard let sidebar = splitViewItems.first else { return false }
        lastReportedCollapse = collapsed
        guard sidebar.isCollapsed != collapsed else { return false }
        isApplyingStoreState = true
        sidebar.isCollapsed = collapsed
        isApplyingStoreState = false
        return true
    }
}

/// The app's window, with one addition: it says when the first responder changed.
///
/// AppKit funnels every focus change through `makeFirstResponder(_:)`, which makes this the single
/// place a click on a pane becomes "that pane has the keyboard" in the store. Without it the model
/// and the screen disagree the moment the user clicks the pane they were not typing in.
final class MainWindow: NSWindow {
    var onFirstResponderChanged: ((NSResponder?) -> Void)?

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let ok = super.makeFirstResponder(responder)
        if ok { onFirstResponderChanged?(firstResponder) }
        return ok
    }
}

// MARK: - Detail view

/// The right-hand half: the terminal surface, the empty state on top of it, and the status strip
/// pinned along the bottom.
///
/// The status bar installs its own 30 pt height constraint (`StatusBarView.init`), so this only
/// pins its three edges — adding a second height constraint here would be a conflict waiting for
/// the first layout pass.
///
/// **The terminal follows the safe area at the top, not the view's edge.** The window is
/// `.fullSizeContentView` with a transparent titlebar, so the content view really does extend up
/// behind the toolbar — pinning to `topAnchor` draws the first rows of the grid underneath the
/// toolbar, where the ＋ menu and the search field sit on top of them (M2.5). What sits there
/// instead is `ChromeViewController`'s header backdrop. `safeAreaLayoutGuide` carries the window's
/// `contentLayoutRect`, so it is the titlebar+toolbar height on screen and zero everywhere else (a
/// headless render is unaffected).
final class DetailViewController: NSViewController {
    let terminalContainer = NSView()
    /// The pane tree. It replaced a single injected terminal view with the pane split; everything else about
    /// this layout — the safe-area top pin, the empty state as a z=2 sibling, the status bar's own
    /// height constraint — is untouched.
    let paneContainer: PaneContainerView
    /// Above the panes, and 0 pt tall for a session with one tab — so a single-terminal session's
    /// layout is exactly what it was before the pane split.
    let tabStrip: TabStripView
    /// A file tab's read-only viewer, laid exactly over the panes and hidden while a terminal tab
    /// is on screen. The panes stay laid out underneath so switching back never resizes a pty.
    let fileViewer: FileViewerView
    private var tabStripHeight: NSLayoutConstraint!
    let statusBar: StatusBarView
    let emptyState: NSView

    /// Shows or hides the strip. At 0 pt the panes reach the safe-area top exactly as they did
    /// before there were tabs, so `terminalRespectsTheSafeArea` still means what it did.
    func setTabStripVisible(_ visible: Bool) {
        let height = visible ? TabStripMetrics.stripHeight : 0
        guard tabStripHeight.constant != height else { return }
        tabStripHeight.constant = height
        tabStrip.isHidden = !visible
    }

    /// Puts the changes viewer over the terminal container — panes, tab strip and empty state
    /// alike — leaving the status bar below it visible, as 2c.2 draws it. Added last, so it is
    /// above the container in z; hidden until `ChangesViewerController.present`.
    func install(changesView: NSView) {
        changesView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(changesView)
        NSLayoutConstraint.activate([
            changesView.topAnchor.constraint(equalTo: terminalContainer.topAnchor),
            changesView.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
            changesView.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),
            changesView.bottomAnchor.constraint(equalTo: terminalContainer.bottomAnchor),
        ])
    }

    /// The empty state's caption. A no-op when the view is the plain `NSView` a test injected.
    var emptyStateMessage: String {
        get { (emptyState as? EmptyStateView)?.message ?? "" }
        set { (emptyState as? EmptyStateView)?.message = newValue }
    }

    private var theme: Theme

    init(paneContainer: PaneContainerView, statusBar: StatusBarView, theme: Theme) {
        self.paneContainer = paneContainer
        self.tabStrip = TabStripView(theme: theme)
        self.fileViewer = FileViewerView(theme: theme)
        self.statusBar = statusBar
        self.theme = theme
        self.emptyState = DetailViewController.makeEmptyState(theme: theme)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used; tkzmux builds views in code") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 940, height: 820))
        root.wantsLayer = true
        root.layer?.backgroundColor = theme.terminalBackground.cgColor

        terminalContainer.translatesAutoresizingMaskIntoConstraints = false
        terminalContainer.wantsLayer = true
        terminalContainer.layer?.backgroundColor = theme.terminalBackground.cgColor

        paneContainer.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        terminalContainer.addSubview(tabStrip)
        terminalContainer.addSubview(paneContainer)
        fileViewer.translatesAutoresizingMaskIntoConstraints = false
        fileViewer.isHidden = true
        terminalContainer.addSubview(fileViewer)
        fileViewer.layer?.zPosition = 1
        terminalContainer.addSubview(emptyState)
        emptyState.layer?.zPosition = 2

        root.addSubview(terminalContainer)
        root.addSubview(statusBar)
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            terminalContainer.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            terminalContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            terminalContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            terminalContainer.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            tabStrip.topAnchor.constraint(equalTo: terminalContainer.topAnchor),
            tabStrip.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
            tabStrip.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),

            paneContainer.topAnchor.constraint(equalTo: tabStrip.bottomAnchor),
            paneContainer.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
            paneContainer.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),
            paneContainer.bottomAnchor.constraint(equalTo: terminalContainer.bottomAnchor),

            fileViewer.topAnchor.constraint(equalTo: paneContainer.topAnchor),
            fileViewer.leadingAnchor.constraint(equalTo: paneContainer.leadingAnchor),
            fileViewer.trailingAnchor.constraint(equalTo: paneContainer.trailingAnchor),
            fileViewer.bottomAnchor.constraint(equalTo: paneContainer.bottomAnchor),

            emptyState.topAnchor.constraint(equalTo: terminalContainer.topAnchor),
            emptyState.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: terminalContainer.bottomAnchor),

            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        tabStripHeight = tabStrip.heightAnchor.constraint(equalToConstant: 0)
        tabStripHeight.isActive = true

        view = root
    }

    func setTheme(_ theme: Theme) {
        self.theme = theme
        view.layer?.backgroundColor = theme.terminalBackground.cgColor
        terminalContainer.layer?.backgroundColor = theme.terminalBackground.cgColor
        statusBar.theme = theme
        paneContainer.apply(theme: theme)
        if let url = fileViewer.url { fileViewer.show(url, theme: theme, home: NSHomeDirectory()) }
        (emptyState as? EmptyStateView)?.apply(theme: theme)
    }

    static func makeEmptyState(theme: Theme) -> NSView {
        let view = EmptyStateView()
        view.apply(theme: theme)
        return view
    }
}

/// "No session selected · ⌘N". Drawn rather than stacked so it rasterises headlessly (a windowless
/// `NSView` subtree does not render, a layer does).
final class EmptyStateView: NSView {
    /// Nothing is selected at all.
    static let noSelectionMessage = "No session selected \u{00B7} \u{2318}N"
    /// A row *is* selected but has no terminal behind it. Since M5.2 a restored row is reopened
    /// the moment it is shown, so this is only ever seen when that reopen could not spawn a shell
    /// (see ``missingDirectoryMessage(_:)`` for the usual reason). Saying "no session selected"
    /// under a highlighted sidebar row would simply be untrue.
    static let notRunningMessage = "Session not running \u{00B7} \u{2318}R to resume"

    /// The reopen found none of the session's directories on disk.
    static func missingDirectoryMessage(_ path: String) -> String {
        "Directory missing \u{00B7} \(path)"
    }

    /// What the label says.
    var message: String = EmptyStateView.noSelectionMessage {
        didSet { if message != oldValue, let theme = lastTheme { apply(theme: theme) } }
    }

    private var lastTheme: Theme?
    private let textLayer = CATextLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(textLayer)
        textLayer.alignmentMode = .center
        textLayer.truncationMode = .end
        textLayer.contentsScale = 2
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("EmptyStateView is code-only") }

    override var isFlipped: Bool { false }

    func apply(theme: Theme) {
        lastTheme = theme
        layer?.backgroundColor = theme.terminalBackground.cgColor
        let font = Theme.Fonts.ui(theme.fontUI.title)
        textLayer.string = NSAttributedString(string: message, attributes: [
            .font: font,
            .foregroundColor: theme.foregroundMuted.nsColor,
        ])
        textLayer.font = font
        textLayer.fontSize = font.pointSize
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height: CGFloat = 24
        textLayer.frame = CGRect(
            x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }
}

// MARK: - Main window

/// The application's main window: sidebar, terminal, status bar, toolbar, palette and menus.
@MainActor
public final class MainWindowController: NSObject, NSWindowDelegate {

    // MARK: Geometry (artboard 2c is 1240×820)

    /// The whole window, titlebar included — the artboard is drawn at this size.
    public static let defaultWindowSize = NSSize(width: 1240, height: 820)
    public static let minimumContentSize = NSSize(width: 720, height: 420)
    /// Sidebar width and minimum, shared with the sidebar's own metrics so there is one number.
    public static let sidebarWidth = CGFloat(SidebarMetrics.sidebarWidth)
    public static let sidebarMinWidth = CGFloat(SidebarMetrics.sidebarMinWidth)

    // MARK: Pieces

    public let window: NSWindow
    public let store: AppStore
    public let host: any TerminalHost
    public let sidebar: SidebarViewController
    public let toolbarController: MainToolbarController
    public let statusBar: StatusBarView
    public let palette: CommandPaletteController
    /// The overlay's Transcripts section (design 2c.6). Indexes nothing until the user types.
    let transcriptSearch = TranscriptSearchService()
    /// The in-flight async half of a query, cancelled by the next keystroke.
    private var searchTask: Task<Void, Never>?
    /// Stamps each async run so a slow one cannot overwrite a newer one's results.
    private var searchGeneration = 0
    public let newSessionMenu: NewSessionMenu
    public let dispatcher: MenuDispatcher
    /// Every way a shell gets behind a row (M5.2): start, reopen, resume, close, remove.
    public let launcher: SessionLauncher

    let splitViewController: MainSplitViewController
    /// The window's content view controller: the split view plus the header backdrop.
    let chrome: ChromeViewController
    /// Hold ⌘ alone for two seconds and this lists the shortcuts.
    let cheatSheet: CheatSheetOverlayController
    /// ⌥⌘P — the selected session's first prompt and Claude's recap, as a glass card over the
    /// terminal (design 2c.5).
    public let promptCard: PromptCardController
    /// The view-only changes viewer over the terminal (design 2c.2).
    let changes: ChangesViewerController
    /// The rebase sheet (design 5a/5b): ⌥⌘R, or the `⤿ 7 behind main` chip in the status bar.
    public let rebaseSheet: RebaseSheetController
    /// The "Delete worktree…" sheet (TKZ-70): a `WT` row's context menu. Same family as the
    /// rebase sheet — see `Sheets/GlassSheet.swift`.
    public let deleteWorktreeSheet: DeleteWorktreeSheetController
    /// Its bulk twin (TKZ-70): Group › "Delete merged worktrees…".
    public let deleteMergedWorktreesSheet: DeleteMergedWorktreesSheetController
    /// The Settings window (design 7a–d): ⌘,. Holds the preference switches that used to
    /// be app-menu items; the store is still the only writer.
    let settings: SettingsWindowController
    /// The activity feed (⌘I): the catch-up inbox of every row's turns and prompts, over the
    /// terminal like the prompt card.
    let activityFeed: ActivityFeedController
    let detail: DetailViewController
    /// The pane tree. `paneContainer.paneView(for:)` is the per-pane view; `terminalView` below
    /// is the focused one, which is what almost every caller means.
    public var paneContainer: PaneContainerView { detail.paneContainer }
    /// The focused pane's terminal view, or the container when there is no pane.
    ///
    /// A computed property since the pane split: with one terminal per row this was the one injected view
    /// and every caller could hold it, but "the terminal" now depends on which pane has focus.
    /// The *terminal*, not its chrome: this is what takes the keyboard.
    public var terminalView: NSView {
        guard let id = store.state.selection.flatMap({ store.state.sessions[$0]?.focusedTerminalID }),
            let view = panes[id]?.view ?? detail.paneContainer.contentView(for: id)
        else { return detail.paneContainer }
        return view
    }

    /// One pane's collaborators. `TerminalInputController` and `MouseController` are both
    /// per-*view* by construction, so a pane owns its own rather than the window owning one pair.
    @MainActor
    final class PaneController {
        let id: TerminalID
        /// The terminal view: first responder, input delegate, mouse target.
        let view: NSView
        /// What the split container arranges: the header and the ring around `view`.
        let chrome: PaneChromeView
        let metalView: TerminalMetalView?
        let input = TerminalInputController()
        let mouse = MouseController()

        init(id: TerminalID, view: NSView, theme: Theme) {
            self.id = id
            self.view = view
            self.chrome = PaneChromeView(content: view, theme: theme)
            self.metalView = view as? TerminalMetalView
        }
    }

    /// Live panes, by terminal. Rebuilt by `applyPaneTree`, which reuses entries rather than
    /// re-creating them: a new view means a detached and re-attached surface, i.e. a `DIRTY_FULL`
    /// flash on a pane the user did not touch.
    private(set) var panes: [TerminalID: PaneController] = [:]
    /// Each row's read-only file tabs. Window state, never persisted: see `FileTabs`.
    private(set) var fileTabs: [SessionID: FileTabs] = [:]
    /// Makes the view for a pane. The real window supplies a `TerminalMetalView`; tests supply a
    /// plain focusable `NSView`, which is what keeps the suite GPU-free.
    private let terminalViewFactory: (TerminalID) -> NSView
    /// The pre-built view, vended to the first pane that asks while no live pane holds it. See
    /// `freeSharedView()` for why "holds" is decided by `panes`, not by `superview`.
    private let sharedView: NSView?
    /// Guards the view→store→view focus loop.
    private var isApplyingFocus = false
    /// The home directory the pane headers abbreviate to `~`. Injected, like the launcher's.
    private let home: String

    /// The real Metal view, when there is one (`init(store:renderContext:)`). `nil` in tests.
    public private(set) var metalView: TerminalMetalView?
    /// Cell size in device pixels, from the shared render context. `nil` when there is no renderer
    /// (the injected-host initialiser), which is what makes `projectedLaunchSize` decline rather
    /// than invent a grid. Set by tests that want to assert the projection.
    var launchCellMetrics: (() -> (width: Int, height: Int))?
    /// Keyboard/IME. Held strongly — the view's `inputDelegate` is weak.
    public let inputController = TerminalInputController()
    /// Mouse reporting, selection and the clipboard. Held strongly for the same reason.
    public let mouseController = MouseController()
    private var commandKeyMonitor: Any?

    private var theme: Theme
    private var storeToken: AppStore.ObserverToken?
    /// Drains `host.events` for the lifetime of the window.
    private var eventPump: Task<Void, Never>?
    /// Where OSC 52 / OSC 1337 / OSC 5522 clipboard writes go. Tests swap in a fake so they never
    /// touch the user's real clipboard.
    var pasteboardWriter: any PasteboardWriting = SystemPasteboardWriter()
    private var isApplyingStoreFrame = false

    /// Debounces `recordSidebarWidth()` until the sidebar has stopped moving.
    private var sidebarSettleTask: Task<Void, Never>?
    /// The same, for a pane divider.
    private var paneSettleTask: Task<Void, Never>?
    /// The width this controller last pushed onto the split view, so a chrome delivery that changed
    /// something else cannot re-place a divider the user has since dragged.
    private var lastAppliedSidebarWidth: CGFloat?

    /// A launch-time message shown in the status strip; see ``showNotice(_:)``.
    private var transientNotice: String?
    private var noticeTimer: DispatchSourceTimer?
    /// The next edge of the selected row's "Starting Claude…" overlay — its 2 s appearance or
    /// its give-up. One-shot, re-armed by `applyStartupOverlay` on every delivery that matters.
    private var startupOverlayTimer: DispatchSourceTimer?
    /// Snapshots every live session periodically (M5.2), so a crash loses at most this much screen.
    private var snapshotTimer: DispatchSourceTimer?
    /// Re-renders the status strip once a minute so `resets 4d 12h` counts down (M4.2). Nothing
    /// else in the app is time-dependent enough to need a clock, and `StatusBarView` only redraws
    /// when the model actually differs, so a minute in which nothing changed costs one comparison.
    private var statusTickTimer: DispatchSourceTimer?
    public static let statusTickInterval: TimeInterval = 60
    /// "On a 5-min timer for live sessions".
    public static let snapshotInterval: TimeInterval = 300
    /// What the last lazy reopen of the selected row said, for the empty-state caption.
    private var lastReopenFailure: SessionLauncher.Failure?
    /// Internal rather than private so the width tests can read what layout actually got.
    var sidebarWidthConstraint: NSLayoutConstraint?
    private let logger = Logger(subsystem: "se.tkz.tkzmux", category: "mainwindow")

    // MARK: Init

    /// The assembling initialiser. Everything with a filesystem or a GPU behind it is injected.
    ///
    /// - Parameters:
    ///   - sharedView: a pre-built pane view, handed to the first pane that asks while no live pane
    ///     holds it (`freeSharedView()`); `nil` means every pane comes from the factory.
    ///   - terminalViewFactory: makes a **fresh** view for a pane. It is never asked for one the
    ///     shared view can serve.
    public init(
        store: AppStore,
        host: any TerminalHost,
        sharedView: NSView? = nil,
        terminalViewFactory: @escaping (TerminalID) -> NSView,
        theme: Theme? = nil,
        home: String = NSHomeDirectory()
    ) {
        self.store = store
        self.host = host
        self.sharedView = sharedView
        self.terminalViewFactory = terminalViewFactory
        // `nil` means "whatever the restored state says", so the parameter can never silently
        // disagree with `AppState.themePreset`. Callers that pass one are tests pinning a preset.
        let theme = theme ?? Theme.preset(store.state.themePreset)
        self.theme = theme
        self.home = home
        self.launcher = SessionLauncher(store: store, host: host, home: home)

        self.sidebar = SidebarViewController(store: store, theme: theme)
        self.toolbarController = MainToolbarController(theme: theme)
        self.statusBar = StatusBarView(theme: theme, model: .empty)
        self.palette = CommandPaletteController(state: store.state, mode: .all, theme: theme)
        self.newSessionMenu = NewSessionMenu(theme: theme)
        self.dispatcher = MenuDispatcher()
        self.detail = DetailViewController(
            paneContainer: PaneContainerView(), statusBar: statusBar, theme: theme)
        let splitViewController = MainSplitViewController()
        self.splitViewController = splitViewController
        let cheatSheet = CheatSheetOverlayController(theme: theme)
        self.cheatSheet = cheatSheet
        self.promptCard = PromptCardController(theme: theme)
        self.changes = ChangesViewerController(theme: theme)
        self.rebaseSheet = RebaseSheetController(theme: theme)
        self.deleteWorktreeSheet = DeleteWorktreeSheetController(theme: theme)
        self.deleteMergedWorktreesSheet = DeleteMergedWorktreesSheetController(theme: theme)
        self.settings = SettingsWindowController(store: store, theme: theme)
        self.activityFeed = ActivityFeedController(store: store, theme: theme)
        self.chrome = ChromeViewController(
            splitViewController: splitViewController, overlay: cheatSheet.view, theme: theme)

        let frame = store.state.windowFrame
            ?? NSRect(origin: .zero, size: MainWindowController.defaultWindowSize)
        let window = MainWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        self.window = window

        super.init()

        // The view→store half of focus. Every change of first responder goes through
        // `makeFirstResponder` — a click, ⌘⌥-arrows, tabbing — so overriding it is the one
        // deterministic hook, and it works with a plain `NSView` in a headless test. (KVO on
        // `firstResponder` is undocumented and was not worth relying on.)
        window.onFirstResponderChanged = { [weak self] responder in
            self?.firstResponderChanged(to: responder)
        }

        launcher.gridSize = { [weak self] terminal in
            self?.launchSize(for: terminal) ?? TerminalSize(rows: 40, cols: 120)
        }
        // Removing a row must drop its per-session caches too. `fullMessages` in particular holds
        // a whole Stop message — arbitrarily long — and without this the app kept one per session
        // id it had *ever* seen, for as long as it ran. Wired here rather than in the `agents`/`git`
        // observers so it survives either of them being set, unset, or replaced.
        launcher.onRemoved = { [weak self] id in
            self?.agents?.forget(id)
            self?.git?.forget(id)
        }
        buildSplitView()
        configureWindow()
        wireSidebar()
        wireToolbar()
        wirePalette()
        wireCheatSheet()
        wirePromptCard()
        wireActivityFeed()
        wireChangesViewer()
        wireTabStrip()
        wireSettings()
        registerMenuHandlers()
        observeStore()
        startEventPump()
        startSnapshotTimer()
        startStatusTickTimer()

        applySidebarVisible(store.state.sidebarVisible)
        applySelection(focusTerminal: false)
        updateStatusBar()
        updateToolbarTitle()
        updateRunButton(refresh: true)
    }

    /// The single-view initialiser, for callers that drive the window with one terminal.
    ///
    /// The injected view is vended to whichever pane claims it while no live pane holds it, and is
    /// free again when that pane leaves the tree. Binding it to the first id ever asked for instead
    /// would hand it to whatever the store happened to have selected at init and leave every later
    /// row with an inert stub.
    ///
    /// A caller that splits under this initialiser gets one real terminal and stand-ins for the
    /// rest; splitting for real wants the factory initialiser.
    public convenience init(
        store: AppStore,
        host: any TerminalHost,
        terminalView: NSView,
        theme: Theme? = nil,
        home: String = NSHomeDirectory()
    ) {
        self.init(
            store: store, host: host, sharedView: terminalView,
            terminalViewFactory: { _ in FocusableStubView() },
            theme: theme, home: home)
    }

    /// The real window: builds the `TerminalMetalView`, the `TerminalViewHost` behind it, and
    /// wires keyboard, mouse and ⌘C/⌘V. `AppDelegate` is the only caller.
    /// - Parameters:
    ///   - snapshots: where `.ghsnap` files go, for the host *and* the compressor's snapshot hook.
    ///   - tkzmuxDirectory: the application-support directory (`ZDOTDIR`, `TKZMUX_BIN`, the socket);
    ///     `nil` means the real one.
    ///
    /// Both are injected for the same reason the designated initialiser injects everything with a
    /// filesystem behind it: a test must never write to `~/Library/Application Support/tkzmux`
    /// (shared agent brief, hard rule 8), and `TerminalViewHost.init` creates its `zsh` directory
    /// eagerly. The app passes neither.
    public convenience init(
        store: AppStore,
        renderContext: TerminalRenderContext,
        theme: Theme? = nil,
        snapshots: SnapshotStore = .standard(),
        tkzmuxDirectory: URL? = nil
    ) {
        let view = TerminalMetalView(
            renderContext: renderContext,
            frame: NSRect(x: 0, y: 0, width: 940, height: 760))
        // Idle compression is what keeps N idle sessions from each sitting on their full
        // `SCROLLBACK_MAX_BYTES`. docs/perf.md measures it taking 30 filled sessions from 577 MiB
        // of footprint to 26 MiB for 113 ms of work; without it the app stays on the 577 MiB side.
        // `TerminalIdleCompressor`'s defaults *are* the production values (60 s idle, 5 s tick),
        // so only the snapshot hook is supplied here — the dev window overrides them from env
        // instead, which is the only reason it spells them out.
        //
        // The id the hook is handed is a `TerminalID` since stage 2, so each *pane* snapshots to
        // its own `.ghsnap` — which is what the per-pane snapshot restore already expects.
        let compressor = TerminalIdleCompressor(
            saveSnapshot: { id, session in
                // Snapshot *before* compressing (docs/perf.md → *rehydration is real*): reading a
                // compressed session's history back rehydrates the pages compression just released.
                // Runs on the compressor's own `.utility` queue; `SnapshotStore` is a value type.
                guard let data = try? session.snapshot(),
                      let report = try? snapshots.save(data, for: id) else { return 0 }
                return report.byteCount
            })
        let host = TerminalViewHost(
            renderContext: renderContext,
            defaultGrid: { [weak view] in
                view?.gridSizeForBounds() ?? TerminalSize(rows: 40, cols: 120)
            },
            snapshots: snapshots,
            tkzmuxDirectory: tkzmuxDirectory,
            compressor: compressor)
        // `view` is vended to whichever pane is claiming one while no pane holds it — see the
        // single-view initialiser above for why that is not "the first id". Every further pane
        // gets its own view over the same render context, which is what `TerminalRenderContext`
        // was built for.
        self.init(
            store: store, host: host, sharedView: view,
            terminalViewFactory: { _ in
                TerminalMetalView(
                    renderContext: renderContext, frame: NSRect(x: 0, y: 0, width: 480, height: 760))
            },
            theme: theme)
        self.metalView = view
        self.launchCellMetrics = { (renderContext.metrics.width, renderContext.metrics.height) }
        wireWindowInput(host: host)
        // The timer source comes back suspended; nothing compresses until this runs.
        compressor.start()
    }

    // No `deinit`: the ⌘C/⌘V monitor is removed in ``shutdown()``. A `deinit` cannot touch it —
    // `NSEvent`'s monitor token is `Any`, which a nonisolated deinit may not read under Swift 6.

    // MARK: Assembly

    private func buildSplitView() {
        // A *plain* item, not `sidebarWithViewController:`. On macOS 26 the sidebar flavour wraps
        // its view in a concentric glass container — rounded corners, an 8 pt inset and a vibrancy
        // backdrop — which is not what artboard 2c draws: a flat column on `sidebarBackground`
        // with a 1 pt border against the terminal. A plain item gives the view the whole column
        // and the thin divider is the border. Collapsing, thickness and holding priority are all
        // set by hand below, so nothing the sidebar flavour configured is lost.
        let sidebarItem = NSSplitViewItem(viewController: sidebar)
        // The initial width is a *constraint*, not a divider position: an autolayout split view
        // ignores `setPosition` until it has been laid out in a real window, and a headless
        // assembly would otherwise come up with an 8 pt sidebar. The priority sits just above the
        // item's holding priority so the constraint wins the initial layout, and a divider drag —
        // which the split view expresses at a far higher priority — still wins over it.
        sidebarWidthConstraint = sidebar.view.widthAnchor.constraint(
            equalToConstant: restoredSidebarWidth)
        sidebarWidthConstraint?.priority = NSLayoutConstraint.Priority(
            NSLayoutConstraint.Priority.defaultLow.rawValue + 1)
        sidebarWidthConstraint?.isActive = true
        sidebarItem.minimumThickness = Self.sidebarMinWidth
        sidebarItem.maximumThickness = 520
        sidebarItem.canCollapse = true
        sidebarItem.holdingPriority = .defaultLow
        // `.automatic` would let AppKit collapse the sidebar behind our back on a narrow window,
        // and the store would never learn about it.
        sidebarItem.collapseBehavior = .preferResizingSplitViewWithFixedSiblings

        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 400
        detailItem.canCollapse = false

        splitViewController.addSplitViewItem(sidebarItem)
        splitViewController.addSplitViewItem(detailItem)
        splitViewController.splitView.dividerStyle = .thin
        splitViewController.onSidebarCollapseChanged = { [weak self] collapsed in
            guard let self, self.store.state.sidebarVisible == collapsed else { return }
            self.store.update { $0.setSidebarVisible(!collapsed) }
        }
        splitViewController.onSidebarGeometryChanged = { [weak self] in
            self?.recordSidebarWidthWhenSettled()
        }
    }

    /// The window's own colours. Split out of `configureWindow` because the ☾/☀ toggle has to redo
    /// exactly this: the titlebar material, the toolbar and every system control take their colours
    /// from the window's appearance, not from our tokens, so a dark preset in an `.aqua` window
    /// gives a white titlebar over dark content. `isDark` is the token the theme file sanctions
    /// branching on — the palette and the prompt card already use it for their own panels.
    private func applyWindowAppearance(_ theme: Theme, to window: NSWindow) {
        window.backgroundColor = theme.windowBackground.nsColor
        window.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
    }

    private func configureWindow() {
        window.title = "tkzmux"
        window.titleVisibility = .hidden
        // The titlebar is transparent and the content extends under it; `ChromeViewController`
        // paints its own behind-window vibrancy there (the glass behind the ＋ menu and the search
        // field) with the design's 1 pt bottom border. AppKit's own titlebar material was tried on
        // 2026-09-08 and came out nearly opaque with no transparency knob; the M2.2–M2.5 setup had
        // the transparent titlebar but nothing translucent behind it, so it read as a flat strip.
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Compact: the bar is the traffic lights' height plus a little, not the 52 pt a
        // `.unified` toolbar takes — the terminal gets the rows back.
        window.toolbarStyle = .unifiedCompact
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.minSize = Self.minimumContentSize
        applyWindowAppearance(theme, to: window)
        window.contentViewController = chrome
        window.toolbar = toolbarController.toolbar
        window.delegate = self
        // Realise the titlebar and the toolbar *before* placing the window: AppKit lays a toolbar
        // out lazily and, when it does, re-derives the frame from the content size — with a
        // non-full-size content view a frame applied before that point came back 52 pt taller (a
        // stored 700 pt window relaunched at 752 pt; reproduced 2026-09-08). Harmless with
        // `.fullSizeContentView`, where content and frame coincide, and kept so the placement does
        // not depend on that style bit.
        window.layoutIfNeeded()
        window.setFrame(
            store.state.windowFrame ?? NSRect(origin: .zero, size: Self.defaultWindowSize),
            display: false)
        // The divider position is a *layout* decision, so it only sticks after the window has a
        // size; `minimumThickness` alone would leave the sidebar at whatever AppKit picked.
        window.contentView?.layoutSubtreeIfNeeded()
        // …and now the seeding constraint has to go, or it wins every subsequent layout pass and
        // the sidebar can never be anything but its constant. Reproduced headlessly: with the
        // constraint active, `setPosition(380)` left the sidebar at 300, which is exactly the
        // reported "drag it, let go, it snaps back" — the drag wins while the mouse is down and
        // autolayout re-asserts the constant on mouse-up. From here on `setPosition` is the
        // mechanism, and it works because the split view has now been laid out.
        deactivateSidebarWidthSeed()
        applySidebarWidth(force: true)
    }

    /// Retires the width constraint after it has done its one job. Idempotent.
    private func deactivateSidebarWidthSeed() {
        sidebarWidthConstraint?.isActive = false
    }

    /// The divider position the sidebar comes up at: what the user last left it at, clamped to what
    /// the split view will actually allow, else the design's 300 pt.
    var restoredSidebarWidth: CGFloat {
        guard let width = store.state.sidebarWidth, width >= Self.sidebarMinWidth else {
            return Self.sidebarWidth
        }
        return min(width, 520)
    }

    private func wireSidebar() {
        sidebar.onNewSession = { [weak self] groupID in
            self?.presentNewSessionMenu(for: groupID)
        }
        sidebar.onNewGroup = { [weak self] in self?.presentNewGroupPanel() }
        // The × on a hovered row: the same verb as ⌘W, confirmation included.
        sidebar.onRemoveSession = { [weak self] id in self?.removeSession(id) }
        sidebar.onSessionContextMenu = { [weak self] id in self?.sessionContextMenu(for: id) }
        sidebar.onGroupContextMenu = { [weak self] id in self?.groupContextMenu(for: id) }
    }

    // MARK: New group

    /// Overrides the new-group name sheet: returns the name, or nil for cancel. Tests set it —
    /// a sheet needs a key window and a run loop.
    public var groupNamePrompt: (() -> String?)?

    /// "＋ New group": asks for a name (see ``createGroup(named:)``). The group starts as a
    /// bucket; *Set Repo…* on its context menu attaches a repo afterwards, and so does its first
    /// *New session in …* (``presentSetRepoAndStartPanel(for:)``).
    public func presentNewGroupPanel() {
        if let groupNamePrompt {
            guard let answer = groupNamePrompt() else { return }
            createGroup(named: answer)
            return
        }
        let alert = NSAlert()
        alert.messageText = "New Group"
        alert.informativeText = "Name it. To give it a repo, right-click the group and pick Set Repo\u{2026}"
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "Group name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.createGroup(named: field.stringValue)
            self.focusTerminalIfSessionShown()
        }
    }

    /// "In another repo…" (M5.2): a folder picker, and the new group's first session starts at
    /// once — `claude` in the chosen folder. Choosing a folder that already roots a group launches
    /// into that group.
    public func presentAnotherRepoPanel() {
        presentFolderPanel(prompt: "Start here",
                           message: "Choose a repo. It becomes a group, and the agent starts in it.") { [weak self] url in
            guard let self, let groupID = self.createGroup(from: url) else { return }
            self.startClaude(in: groupID)
        }
    }

    /// "New session in X…" on a group that has no repo yet: a folder picker, and the group's first
    /// session starts at once — the folder becomes the group's `repoRoot`, `claude` starts in it.
    /// No launch menu first: for a bucket both of its `claude` rows would be disabled, and its only
    /// live row ("In another repo…") makes a *new* group, which is not what a click on this group
    /// asked for.
    ///
    /// The folder is taken at its word even when another group is already rooted there: the click
    /// named *this* group, so this group gets the repo and the session. Redirecting into the group
    /// that happened to own the folder — which is what this did until 2026-09-21 — left the clicked
    /// group empty and rootless while a session appeared somewhere the user had not asked for, with
    /// nothing said about it. Two groups on one repo is a real arrangement anyway: same checkout,
    /// different agent or account.
    public func presentSetRepoAndStartPanel(for id: GroupID) {
        guard let group = store.state.groups[id] else { return }
        presentFolderPanel(
            prompt: "Start here",
            message: "Choose the repo for \u{201C}\(group.name)\u{201D}. It becomes the group\u{2019}s repo, and the agent starts in it."
        ) { [weak self] url in
            guard let self else { return }
            self.store.update { $0.setGroupRepoRoot(id, path: url.standardizedFileURL.path) }
            self.startClaude(in: id)
        }
    }

    /// `claude` in `groupID`'s repo root, the way "In repo root" on the launch menu does it. The
    /// menu is re-``NewSessionMenu/configure(state:groupID:)``d first: its `group` is a value copy,
    /// so a launch resolved against the copy from before the store write would see the old
    /// `repoRoot` (`nil`, for a group that just got one) and resolve to nothing.
    private func startClaude(in groupID: GroupID) {
        store.flush()
        newSessionMenu.configure(state: store.state, groupID: groupID)
        guard let launch = newSessionMenu.repoRootLaunch() else { return }
        newSessionMenu.perform(launch)
    }

    /// Overrides the folder picker: returns the folder, or nil for cancel. Tests set it — an
    /// `NSOpenPanel` sheet needs a key window and a run loop.
    public var folderPrompt: ((String) -> URL?)?

    private func presentFolderPanel(prompt: String, message: String, completion: @escaping (URL) -> Void) {
        if let folderPrompt {
            if let url = folderPrompt(prompt) { completion(url) }
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        panel.message = message
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            completion(url)
        }
    }

    /// Adds a group rooted at `folder` (it comes up expanded, as every new group does). The group
    /// is named after the folder; the folder is its `repoRoot`, so the new-session menu can launch
    /// into it straight away.
    /// Choosing a folder that is already a group's root just selects nothing new — no duplicate.
    @discardableResult
    public func createGroup(from folder: URL) -> GroupID? {
        let path = folder.standardizedFileURL.path
        if let existing = group(rootedAt: path) { return existing.id }
        let name = folder.lastPathComponent.isEmpty ? path : folder.lastPathComponent
        var created: GroupID?
        store.update { state in
            created = state.addGroup(name: name, repoRoot: path).id
        }
        return created
    }

    /// The group rooted at `path`, if any — the **first** one, since roots are not unique. Only
    /// ``createGroup(from:)`` asks: "In another repo…" makes a group *out of* a folder, so an
    /// existing group for that folder is the answer rather than a duplicate. The two paths that
    /// root a group the user pointed at — *Set Repo…* and
    /// ``presentSetRepoAndStartPanel(for:)`` — do not consult this and take the folder as given.
    /// Paths are stored as written, so the stored root is tilde-expanded before the comparison.
    func group(rootedAt path: String) -> Group? {
        // `orderedGroups`, not `groups.values`: a dictionary's first match is not stable, and this
        // decides which group "In another repo…" lands in.
        store.state.orderedGroups.first {
            $0.repoRoot.map { ($0 as NSString).expandingTildeInPath } == path
        }
    }

    /// Adds a bucket group with `name` (it comes up expanded, as every new group does). An empty
    /// or whitespace-only name creates nothing, the same as cancelling. Names are not deduped —
    /// unlike `repoRoot`, a name is not an identity.
    @discardableResult
    public func createGroup(named name: String) -> GroupID? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var created: GroupID?
        store.update { state in
            created = state.addGroup(name: trimmed).id
        }
        return created
    }

    private func wireToolbar() {
        newSessionMenu.configureForSelection(state: store.state)
        newSessionMenu.onLaunch = { [weak self] launch in self?.launch(launch) }
        newSessionMenu.onChooseAnotherRepo = { [weak self] in self?.presentAnotherRepoPanel() }
        newSessionMenu.onSelectAccount = { [weak self] groupID, key in
            self?.setGroupDefaultAccount(groupID, key: key)
        }
        // `>_` is "new terminal" in the design: a bare shell in the selected group's directory,
        // not another way to open the `＋` menu.
        toolbarController.onNewTerminal = { [weak self] in
            guard let self else { return }
            newSessionMenu.configureForSelection(state: store.state)
            guard let launch = newSessionMenu.shellLaunch(fallbackDirectory: NSHomeDirectory())
            else { return }
            newSessionMenu.perform(launch)
        }
        // `◫`/`⬓` — the buttons the design drew disabled behind "Coming later" until the pane split landed.
        toolbarController.onSplitVertically = { [weak self] in
            self?.addTerminal(splitting: .horizontal)
        }
        toolbarController.onSplitHorizontally = { [weak self] in
            self?.addTerminal(splitting: .vertical)
        }
        toolbarController.onToggleTheme = { [weak self] in
            self?.toggleTheme()
        }
        // ▶ Run.
        toolbarController.onRunPrimary = { [weak self] in self?.toggleDevServer() }
        toolbarController.onRunTask = { [weak self] command in
            guard let self, let id = store.state.selection else { return }
            runDevServer(command, for: id, remember: true)
        }
        toolbarController.onCustomRunCommand = { [weak self] in self?.chooseCustomRunCommand() }
        toolbarController.onResetRunCommand = { [weak self] in
            guard let self, let id = store.state.selection else { return }
            store.update { $0.rememberRunCommand(nil, for: id) }
        }
        toolbarController.onRunMenuWillOpen = { [weak self] in self?.updateRunButton(refresh: true) }
    }

    /// The sections that have to read something. Debounced, cancellable, and stamped: a result
    /// only lands if its query is still the one in the field.
    private func scheduleSlowSearch(for query: String) {
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        // Changed paths are already in memory — the git service keeps them from its last refresh —
        // so this half needs no disk and no debounce.
        palette.setFileRows(changedFileRows(matching: query))
        searchTask = Task { [weak self] in
            // One typed word arrives as several keystrokes; only the pause at the end is worth a
            // disk read.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            // Resolved inside the debounce, not before it. A row whose transcript no hook frame
            // has named is located by enumerating its account's `projects/` and stat-ing a
            // candidate in every one of them, per row — which outside the debounce ran on the main
            // thread on every keystroke.
            let targets = self.transcriptTargets()
            guard !targets.isEmpty else {
                self.palette.setTranscriptRows([])
                return
            }
            let results = await transcriptSearch.search(
                query, in: targets, limit: CommandPaletteController.resultLimit)
            guard !Task.isCancelled, generation == searchGeneration, palette.query == query else {
                return
            }
            palette.setTranscriptRows(results.map { $0.row() })
        }
    }

    /// 2c.6's "Files changed": the working-tree paths of every open session, fuzzy-ranked against
    /// the query. Paths, unlike prose, are exactly what fuzzy matching is good at.
    func changedFileRows(matching query: String) -> [FileRow] {
        guard let git else { return [] }
        return Self.fileRows(
            matching: query,
            sessions: store.state.orderedSessions.map { ($0.id, $0.displayTitle) },
            paths: { git.service.changedPaths(for: $0) },
            limit: CommandPaletteController.resultLimit)
    }

    /// The pure half, so the ranking can be asserted without a repo on disk.
    ///
    /// A one-character query is not a search here either (`TranscriptSearchService` draws the same
    /// line): every path in every tree contains every letter.
    static func fileRows(
        matching query: String,
        sessions: [(id: SessionID, title: String)],
        paths: (SessionID) -> [ChangedPath],
        limit: Int
    ) -> [FileRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }
        let pattern = FuzzyMatch.Pattern(trimmed)

        var scored: [(row: FileRow, score: Int)] = []
        for session in sessions {
            for changed in paths(session.id) {
                // Contiguous, like the rest of the overlay: `almi` must not match
                // `M<a>inToo<l>bar<M>anager.sw<i>ft`.
                guard let match = FuzzyMatch.substring(pattern, in: FuzzyMatch.Target(changed.path))
                else { continue }
                scored.append(
                    (
                        FileRow(
                            sessionID: session.id, sessionTitle: session.title,
                            path: changed.path, status: changed.status,
                            matchRanges: match.ranges),
                        match.score
                    ))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            // Same score: the shorter path is the more specific hit, as in `PaletteDataSource`.
            return lhs.row.path.count < rhs.row.path.count
        }
        return scored.prefix(limit).map(\.row)
    }

    /// Every open session that has a transcript on disk. The group filter is *not* applied here:
    /// narrowing the chip must not throw away an index the next keystroke would rebuild.
    private func transcriptTargets() -> [TranscriptSearchService.Target] {
        guard let agents else { return [] }
        return store.state.orderedSessions.compactMap { session in
            guard let path = agents.transcriptPath(for: session.id) else { return nil }
            return TranscriptSearchService.Target(
                sessionID: session.id, title: session.displayTitle, path: path)
        }
    }

    /// Takes the overlay down and drops what it was showing, **without touching focus**.
    func closeSearchOverlay() {
        searchTask?.cancel()
        searchTask = nil
        palette.setTranscriptRows([])
        palette.setFileRows([])
        palette.dismiss()
    }

    /// Ends the search outright: overlay down, keyboard back to the terminal. Esc and an activated
    /// row end here.
    func endSearch() {
        closeSearchOverlay()
        focusTerminalIfSessionShown()
    }

    private func wirePalette() {
        palette.onActivate = { [weak self] result in
            guard let self else { return }
            let wasSearch = palette.presentation == .search
            activate(result)
            // ⌘F's overlay hands the keyboard back to the terminal on the way out; ⇧⌘P's panel just
            // closes, because it is not covering the thing the user was typing into.
            if wasSearch { endSearch() } else { palette.dismiss() }
        }
        // The sections that have to read something (transcripts, changed files) are filled from
        // here: the palette ranks what is already in memory synchronously, and these arrive when
        // they arrive.
        palette.onQueryChanged = { [weak self] query in
            guard let self, palette.presentation == .search else { return }
            guard !query.isEmpty else {
                searchTask?.cancel()
                searchTask = nil
                palette.setTranscriptRows([])
                palette.setFileRows([])
                return
            }
            scheduleSlowSearch(for: query)
        }
    }

    // MARK: - Changes viewer (design 2c.2)

    private func wireChangesViewer() {
        detail.install(changesView: changes.view)
        changes.onDismiss = { [weak self] in self?.focusTerminalIfSessionShown() }
        statusBar.onShowChanges = { [weak self] in self?.toggleChangesViewer() }
        statusBar.onRebaseOntoBase = { [weak self] in self?.toggleRebaseSheet() }
        rebaseSheet.onDismiss = { [weak self] in self?.focusTerminalIfSessionShown() }
        rebaseSheet.onFetched = { [weak self] id in self?.git?.noteFetched(for: id) }
        rebaseSheet.onRebase = { [weak self] id in
            guard let self else { return }
            // `rebaseOntoBase` refuses (a detached HEAD, a merge or rebase already in progress, or
            // the base going missing) without ever reaching `finishRebase`, so it never calls
            // `onRebaseFinished` → `rebaseFinished(for:)` to close the sheet. Flipping the sheet to
            // "Rebasing…" only when it actually started keeps a refusal from leaving the sheet
            // stuck showing that forever, with Cancel disabled and no dismiss path.
            guard self.git?.rebaseOntoBase(id, skipFetch: true) == true else { return }
            self.rebaseSheet.rebaseStarted(for: id)
        }

        deleteWorktreeSheet.onDismiss = { [weak self] in self?.focusTerminalIfSessionShown() }
        deleteWorktreeSheet.onDelete = { [weak self] id, branchDelete in
            self?.performWorktreeDelete(for: id, branchDelete: branchDelete)
        }

        deleteMergedWorktreesSheet.onDismiss = { [weak self] in self?.focusTerminalIfSessionShown() }
        deleteMergedWorktreesSheet.onDelete = { [weak self] ids in
            self?.performMergedWorktreeDeletes(ids)
        }
    }

    // MARK: - Rebase sheet (design 5a/5b)

    /// ⌥⌘R, the Session menu, or a click on the `⤿ 7 behind main` chip: the sheet for the selected
    /// row, or — when it is already up for that row — back to the terminal. A row that is not
    /// behind its base gets a notice instead of an empty sheet, since the palette lists the
    /// command whatever the branch's state.
    public func toggleRebaseSheet() {
        guard let id = store.state.selection, let session = store.state.sessions[id] else {
            showNotice("No session selected", for: .seconds(2))
            return
        }
        if rebaseSheet.isShown, rebaseSheet.sessionID == id {
            rebaseSheet.dismiss()
            return
        }
        let gitSummary = session.git
        guard let base = gitSummary?.baseBranch else {
            showNotice(GitIntegration.notice(for: .noBase, base: nil), for: .seconds(3))
            return
        }
        // The same rule as the chip and `canRebaseOntoBase`: `isOffBase` is also true for a branch
        // that is merely ahead of its base (both counts known, `behindBase == 0`), which would open
        // an empty sheet showing "Nothing to rebase" with the button disabled instead of this notice.
        guard let behind = gitSummary?.behindBase, behind > 0 else {
            showNotice(GitIntegration.notice(for: .onBase, base: base), for: .seconds(3))
            return
        }
        if git?.isRebasing(id) == true {
            showNotice(GitIntegration.notice(for: .rebaseInProgress, base: base), for: .seconds(3))
            return
        }
        var model = RebaseSheetModel(baseRef: base)
        model.behind = gitSummary?.behindBase
        model.shortcut = ShortcutsTable.resolved(state: store.state)[.rebaseOntoBase]?.displayString
        model.agentWorking = session.status == .working
        let request = git?.rebaseRequest(for: id)
        // No coordinator yet (a test harness): nothing to fetch with, so the count shown is the
        // last refresh's and the sheet is ready at once.
        if request == nil { model.phase = .ready }
        rebaseSheet.present(for: id, request: request, model: model, over: rebaseSheetAnchor())
    }

    /// The chip's own frame when it is on the strip, else the detail area: the sheet sits above
    /// the strip either way, at its right.
    private func rebaseSheetAnchor() -> NSRect? {
        detailAnchor()
    }

    // MARK: Delete worktree (TKZ-70)

    /// The row context menu's *Delete worktree…*. Mirrors `toggleRebaseSheet()`: every refusal
    /// gets a notice rather than an empty sheet, since the menu item can be stale by a frame.
    ///
    /// Opened for `id`, which need **not** be the selected row — right-clicking a row does not
    /// select it. The selection is deliberately left alone: the sheet's title names the worktree,
    /// so there is no ambiguity, and stealing the selection would move the terminal out from
    /// under the user.
    func presentDeleteWorktreeSheet(for id: SessionID) {
        guard let session = store.state.sessions[id] else { return }
        let agentName = agents?.adapters[session.agent]?.displayName ?? "the agent"
        if let refusal = git?.deleteWorktreeRefusal(for: id) {
            let name = git?.service.repoInfo(for: id).map { ($0.toplevel as NSString).lastPathComponent }
            showNotice(
                GitIntegration.notice(for: refusal, name: name ?? nil, agent: agentName),
                for: .seconds(3))
            return
        }
        guard let request = git?.deleteWorktreeRequest(for: id) else {
            showNotice(
                GitIntegration.notice(for: .notAWorktreePath, name: nil, agent: agentName),
                for: .seconds(3))
            return
        }

        let summary = session.git
        var model = DeleteWorktreeSheetModel(worktreePath: request.worktreePath)
        model.home = home
        model.branch = request.branch
        model.baseRef = request.base?.ref ?? summary?.baseBranch
        model.agentWorking = session.status == .working
        model.agentDisplayName = agentName
        // Seeded from the last summary so the card is not blank for the instant the survey takes;
        // the survey overwrites all of it, and the buttons stay off until it lands.
        let seed = WorktreeRemoval.classify(summary: summary, pr: summary?.pr)
        model.merge = seed.merge
        model.isDirty = seed.isDirty
        model.dirtyFileCount = seed.dirtyFileCount

        deleteWorktreeSheet.present(
            for: id, request: request, pr: summary?.pr, model: model, over: detailAnchor())
    }

    /// The sheet's Delete. **The order here is the whole of this feature's risk.**
    ///
    /// 1. Capture the request while the row, its `RepoInfo` and its `GitSummary` still exist.
    ///    `WorktreeRemoval.Request` is a value; nothing after this point can invalidate it, and
    ///    nothing downstream looks anything up by session id.
    /// 2. Take the sheet down before any modal alert — a floating `.nonactivatingPanel` left over
    ///    an `NSAlert` is a mess, and `.deleting` already blocks a second Return.
    /// 3. Close the row, with the normal working/waiting confirmation. That is `removeSession`'s
    ///    own rule, not a second one.
    /// 4. Run git out of band on `rebaseQueue`, with no session id: there is no row any more.
    ///
    /// Running git *first* and closing the row on success was the alternative, and it is wrong:
    /// it leaves the row's pty alive with its shell's cwd inside the directory
    /// `git worktree remove` is unlinking. The unlink succeeds on macOS and the shell is left in
    /// a ghost cwd — a live terminal pointed at a directory that no longer has a name — with
    /// whatever it was running still working against files that are gone.
    ///
    /// One residual race, left alone on purpose: a grandchild may still be alive in the directory
    /// between the SIGHUP and the removal landing on the queue. `git worktree remove` does not
    /// care (an open cwd does not block an unlink), and waiting for an arbitrary process tree is
    /// not something a UI action may do.
    func performWorktreeDelete(for id: SessionID, branchDelete: WorktreeRemoval.BranchDelete) {
        guard let model = deleteWorktreeSheet.model, model.canDelete else { return }
        guard var request = git?.deleteWorktreeRequest(for: id) else {
            deleteWorktreeSheet.dismiss()
            showNotice(
                GitIntegration.notice(for: .notAWorktreePath, name: nil, agent: "the agent"),
                for: .seconds(3))
            return
        }
        request.force = model.isDirty && model.acknowledgedDirty
        request.branchDelete = branchDelete
        // The branch comes from the **model**, not the store: the survey re-read `HEAD` a moment
        // ago and may know a name the last `GitSummary` did not. Without this a sheet whose
        // button read "Delete" (branch included) could leave the branch behind, because the
        // request's own `branch` was still nil and `plan` would emit no branch step.
        request.branch = model.branch ?? request.branch
        request.expectedBranch = request.branch

        deleteWorktreeSheet.deleteStarted(for: id)
        deleteWorktreeSheet.dismiss()

        guard confirmCloseForWorktreeDelete(id) else { return }
        launcher.remove(id)
        git?.deleteWorktree(request)
    }

    /// The row's own close confirmation, reused so *Delete worktree…* asks exactly what ⌘W would
    /// — and asks nothing at all for an idle row, which is the common case here. Returns whether
    /// to go ahead; the delete offer itself is suppressed, since the user has already chosen it.
    private func confirmCloseForWorktreeDelete(_ id: SessionID) -> Bool {
        guard let session = store.state.sessions[id] else { return false }
        let name = agents?.adapters[session.agent]?.displayName ?? "the agent"
        guard let plan = Self.closePlan(
            for: session, agentName: name, isMergedWorktree: false,
            worktreePath: nil, branch: nil, home: home)
        else { return true }
        if let confirmClose { return confirmClose(plan) != .cancel }
        if let confirmRemove { return confirmRemove(session) }
        return runCloseConfirmation(plan) != .cancel
    }

    /// The group header's *Delete merged worktrees…*. Every worktree row in the group is a
    /// candidate; the sheet's own survey decides which are actually merged and which are listed
    /// but off.
    func presentDeleteMergedWorktreesSheet(for groupID: GroupID) {
        guard let group = store.state.groups[groupID] else { return }
        let candidates: [DeleteMergedWorktreesSheetController.Candidate] =
            store.state.sessions(in: groupID)
            .filter(\.showsWorktreeBadge)
            .compactMap { session in
                guard let request = self.git?.deleteWorktreeRequest(for: session.id) else { return nil }
                // The path safety rules are the same ones the row menu uses; a row that fails
                // them is not a candidate at all rather than a listed row nobody may tick.
                switch self.git?.deleteWorktreeRefusal(for: session.id) {
                case .notAWorktreePath, .mainCheckout, .containsRepoRoot, .rebaseInProgress,
                    .deleteInProgress:
                    return nil
                default: break
                }
                return .init(
                    id: session.id,
                    title: session.displayTitle,
                    request: request,
                    pr: session.git?.pr,
                    agentWorking: session.status == .working,
                    agentName: agents?.adapters[session.agent]?.displayName ?? "the agent")
            }

        deleteMergedWorktreesSheet.present(
            for: groupID, groupName: group.name, candidates: candidates, over: detailAnchor())
    }

    /// The group sheet's Delete. Same ordering rule as the per-row one (capture, close, then run
    /// git), applied to the whole checked set at once.
    ///
    /// The per-row close confirmation is deliberately **not** re-run here: the checked list *is*
    /// the confirmation, a working row is excluded by construction, and asking N times is exactly
    /// what `removeGroup` already calls out as the wrong shape ("once for the whole group rather
    /// than once per member").
    func performMergedWorktreeDeletes(_ ids: [SessionID]) {
        let requests = deleteMergedWorktreesSheet.checkedRequests()
        guard !requests.isEmpty else { return }
        deleteMergedWorktreesSheet.deleteStarted()
        deleteMergedWorktreesSheet.dismiss()
        for id in ids { launcher.remove(id) }
        git?.deleteWorktrees(requests)
    }

    /// ⇧⌘G, or a click on the status bar's diff chips: the viewer for the selected row's
    /// repository, or — when it is already up — back to the terminal.
    public func toggleChangesViewer() {
        if changes.isShown {
            changes.dismiss()
            return
        }
        guard let id = store.state.selection, let session = store.state.sessions[id] else { return }
        // The repo's toplevel, not the pane's cwd: paths in the viewer are toplevel-relative,
        // and for a worktree that is the worktree's own root. Before `GitStatusService` has
        // detected the repo the cwd is the best guess there is.
        let toplevel = git?.service.repoInfo(for: id)?.toplevel ?? session.effectiveCwd
        guard !toplevel.isEmpty else { return }
        changes.present(for: id, toplevel: toplevel, git: session.git)
    }

    /// The card's data comes from `agents` (set later by `AppDelegate`); only the notice is wired
    /// here. Until the coordinator exists the card shows its empty states.
    private func wirePromptCard() {
        promptCard.onCopied = { [weak self] notice in self?.showNotice(notice, for: .seconds(2)) }
    }

    /// ⌘I. Toggles the activity feed, top-centred over the detail area. The card and the palette
    /// go first: one glass panel at a time.
    public func toggleActivityFeed() {
        if !activityFeed.isShown {
            promptCard.dismiss()
            palette.dismiss()
        }
        activityFeed.toggle(over: detailAnchor())
    }

    /// ↵ on a feed row selects the row (which marks its thread read); the context menu's
    /// *Mark as unread* is the one other thing the feed asks for.
    private func wireActivityFeed() {
        activityFeed.onActivate = { [weak self] id in
            self?.store.update { $0.select(id) }
        }
        activityFeed.onMarkUnread = { [weak self] id in
            self?.store.update { $0.markActivityUnread(id) }
        }
    }

    /// ⌥⌘P. Toggles the card for the selected row, centred on the window.
    public func toggleFirstPromptCard() {
        guard let id = store.state.selection else {
            showNotice("No session selected", for: .seconds(2))
            return
        }
        promptCard.toggle(for: id, over: window.frame)
    }

    /// Opens the first-prompt card on a search hit rather than on the first prompt.
    private func showTranscriptHit(_ hit: TranscriptRow) {
        promptCard.present(
            hit: PromptCardView.HitContent(
                turn: hit.turn,
                glyph: hit.kind.glyph,
                text: hit.excerpt,
                at: hit.at,
                sessionTitle: hit.sessionTitle),
            for: hit.sessionID,
            over: window.frame)
    }

    /// The detail area in screen coordinates — what the activity feed and the glass sheets sit over.
    private func detailAnchor() -> NSRect? {
        let detailView = detail.view
        return detailView.window.map {
            $0.convertToScreen(detailView.convert(detailView.bounds, to: nil))
        }
    }

    private func wireTabStrip() {
        detail.tabStrip.onSelectTab = { [weak self] index in
            guard let self, let id = store.state.selection, let session = store.state.sessions[id]
            else { return }
            switch TabStripTarget.at(index, terminalTabCount: session.tabs.count) {
            case .file(let fileIndex):
                fileTabs[id]?.select(fileIndex)
                applyTabStrip()
            case .terminal(let terminalIndex):
                guard let tab = session.tabs[safe: terminalIndex] else { return }
                fileTabs[id]?.deselect()
                store.update { $0.selectTab(tab.id) }
                // Re-selecting the tab that was already active changes nothing in the store, so
                // nothing would hide the viewer.
                applyTabStrip()
                if let focused = store.state.sessions[id]?.focusedTerminalID { focusPane(focused) }
            }
        }
        detail.tabStrip.onCloseTab = { [weak self] index in
            guard let self, let id = store.state.selection,
                let session = store.state.sessions[id]
            else { return }
            if case .file(let fileIndex) = TabStripTarget.at(index, terminalTabCount: session.tabs.count) {
                fileTabs[id]?.close(fileIndex)
                applyTabStrip()
                return
            }
            guard let tab = session.tabs[safe: index] else { return }
            // The last tab is the row: fall through to Close Session, confirmation and all.
            guard session.tabs.count > 1 else {
                removeSelectedSession()
                return
            }
            for terminal in tab.terminalIDs { host.discard(terminal) }
            store.update { _ = $0.closeTab(tab.id) }
        }
    }

    private func observeStore() {
        storeToken = store.addObserver { [weak self] change in self?.apply(change) }
    }

    /// The window-level half of input: the ⌘C/⌘V monitor and the toolbar title. Everything
    /// per-pane is wired in `makePane`, because both `TerminalInputController` and
    /// `MouseController` are per-*view* by construction.
    private func wireWindowInput(host: TerminalViewHost) {
        host.onDidShow = { [weak self] _ in self?.updateToolbarTitle() }

    }

    /// The cheat sheet, and with it the window's one key monitor.
    ///
    /// `.flagsChanged` is what makes "hold ⌘" observable at all — no responder method sees a
    /// modifier that never becomes a chord. The monitor is installed here, from the designated
    /// initialiser, rather than in ``wireInput(view:host:)``: `handleCommandKey` already declines
    /// when there is no `metalView`, so the copy/paste half stays inert for the plain-view windows
    /// tests build, while the cheat sheet works in both.
    private func wireCheatSheet() {
        cheatSheet.menuProvider = { [weak self] in self?.buildMainMenu() }

        // ⌘C / ⌘V. `TerminalInputController` declines anything with ⌘ held so the menu bar keeps
        // working, and there is deliberately **no Edit menu**: an Edit menu would win the key
        // match and route `copy:`/`paste:` at a first responder that does not implement them.
        commandKeyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged]
        ) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            // Deliberately *not* gated on the first responder the way `handleCommandKey` is:
            // clicking a sidebar row makes the outline view first responder, and holding ⌘ there
            // should still show the sheet.
            switch event.type {
            case .flagsChanged:
                self.cheatSheet.flagsChanged(event.modifierFlags)
            default:
                self.cheatSheet.keyDown(event.modifierFlags)
                if self.handleCommandKey(event) { return nil }
            }
            return event
        }
    }

    /// The terminal keystrokes belong to: the selected row's focused pane, but only once it is
    /// actually attached to a surface. A row restored from `state.json` has a focused leaf in the
    /// model long before it has a pty, and writing to that would be dropped anyway.
    var focusedVisibleTerminalID: TerminalID? {
        guard let id = store.state.selection,
            let terminal = store.state.sessions[id]?.focusedTerminalID,
            host.visibleTerminalIDs.contains(terminal)
        else { return nil }
        return terminal
    }

    /// The pane the first responder belongs to — how ⌘C/⌘V find the terminal the user is in.
    private var focusedPane: PaneController? {
        guard let responder = window.firstResponder as? NSView else { return nil }
        return panes.values.first { $0.view === responder }
    }

    private func handleCommandKey(_ event: NSEvent) -> Bool {
        // Any pane's metal view, not "the" one: with splits there are several, and the chord
        // belongs to whichever has the keyboard.
        guard event.window === window, let pane = focusedPane, let view = pane.metalView else {
            return false
        }
        // Caps Lock is a lock, not a chord.
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(.capsLock)
        guard flags == .command else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": return pane.mouse.copySelection(in: view)
        case "v": return pane.mouse.pasteFromPasteboard(in: view)
        default: return false
        }
    }

    // MARK: - Panes

    /// Rebuilds the tab strip from the selected row.
    private func applyTabStrip() {
        guard let id = store.state.selection, let session = store.state.sessions[id] else {
            detail.setTabStripVisible(false)
            return
        }
        if fileTabs.keys.contains(where: { store.state.sessions[$0] == nil }) {
            fileTabs = fileTabs.filter { store.state.sessions[$0.key] != nil }
        }
        let model = (fileTabs[id] ?? FileTabs()).stripModel(for: session)
        detail.tabStrip.configure(model, theme: theme)
        detail.setTabStripVisible(model.isVisible)
        applyFileViewer()
    }

    // MARK: - File tabs

    /// Opens `url` read-only in a tab of the row that owns `terminal`.
    func openFileTab(_ url: URL, from terminal: TerminalID) {
        guard let id = store.state.sessionID(owning: terminal) else { return }
        openFileTab(url, in: id)
    }

    func openFileTab(_ url: URL, in id: SessionID) {
        fileTabs[id, default: FileTabs()].open(url)
        if store.state.selection == id { applyTabStrip() }
    }

    /// Shows the selected row's active file tab over the panes, or hides the viewer and gives the
    /// keyboard back to the focused pane.
    private func applyFileViewer() {
        let viewer = detail.fileViewer
        guard let id = store.state.selection, let file = fileTabs[id]?.activeFile else {
            guard !viewer.isHidden else { return }
            let viewerHadKeyboard = (window.firstResponder as? NSView)?.isDescendant(of: viewer) ?? false
            viewer.isHidden = true
            if viewerHadKeyboard, let focused = focusedVisibleTerminalID { focusPane(focused) }
            return
        }
        viewer.onOpenFile = { [weak self] url in self?.openFileTab(url, in: id) }
        viewer.show(file, theme: theme, home: home)
        if viewer.isHidden {
            viewer.isHidden = false
            // Keys typed while reading must not land, unseen, in the shell underneath.
            window.makeFirstResponder(viewer.keyView)
        } else if let responder = window.firstResponder as? NSView, responder.isDescendant(of: viewer),
            !responder.isDescendant(of: viewer.keyView)
        {
            // Text tab → image tab (or back): the body that held the keyboard was just hidden.
            window.makeFirstResponder(viewer.keyView)
        }
    }

    /// What a ⌘-clicked path in `terminal` resolves to.
    private func resolveFilePath(_ candidate: String, in terminal: TerminalID) -> URL? {
        guard let session = store.state.session(owning: terminal) else { return nil }
        return FilePathResolver.resolve(
            candidate, bases: FilePathResolver.bases(for: terminal, in: session), home: home)
    }

    /// Builds the pane tree for the current selection, reusing every pane that survives.
    ///
    /// Called from `applySelection`, which the `layout` change bucket drives. Order matters at the
    /// end: the container has to lay out before the host attaches, or a pane's grid is measured at
    /// zero and the shell spawns at 1×1.
    ///
    /// Returns whether the view tree was actually rebuilt (a shape change), as opposed to a
    /// delivery the container absorbed in place (focus, a ratio).
    @discardableResult
    private func applyPaneTree() -> Bool {
        applyTabStrip()
        let tab = store.state.selection.flatMap { store.state.sessions[$0]?.activeTabValue }
        detail.paneContainer.viewForTerminal = { [weak self] id in
            self?.makePane(id).chrome ?? NSView()
        }
        detail.paneContainer.onRatioChanged = { [weak self] leaf, levels, ratio in
            self?.recordRatioWhenSettled(leaf: leaf, levels: levels, ratio: ratio)
        }

        // Panes the tree will no longer show keep no controller: their view is about to leave the
        // tree, and with it the tracking area and the mouse controller's attachment. Before the
        // build, not after, so a departing pane's view is free for a pane that is arriving.
        let live = Set(tab?.visibleTerminalIDs ?? [])
        for (id, pane) in panes where !live.contains(id) {
            pane.mouse.detach()
            panes[id] = nil
        }
        let rebuilt = detail.paneContainer.apply(tab)

        // Before the layout pass, so the first grid measurement — and the attach resize that
        // follows it — already sees the header's height rather than resizing twice.
        applyPaneHeaders()
        applyStartupOverlay()
        window.layoutIfNeeded()
        detail.paneContainer.applyRatios(tab)
        return rebuilt
    }

    /// Shows or hides the "Starting the agent…" overlay on the selected row's boot pane, from the
    /// store's `agentStartup`, the pane's own input modes and the clock, and arms the timer for the
    /// next edge.
    ///
    /// The fact lives in the store because `panes` is pruned on every tab or row switch; the
    /// *timing* lives here because the store has no clock. `StartupOverlayPolicy` turns the dates
    /// and the modes into a phase and a next look; this only acts on them. `now` is a parameter so
    /// the tests can walk the clock by hand instead of sleeping.
    ///
    /// The store fact is deliberately left alone when the pane answers: `agentTerminal(for:in:)`
    /// reads `agentStartup.terminal` to place an arriving launch frame, and ending the startup the
    /// moment the agent's UI appears would race that lookup for no gain. Hiding the overlay is the
    /// whole of the fix; the fact still expires on its own clock.
    func applyStartupOverlay(now: Date = Date()) {
        startupOverlayTimer?.cancel()
        startupOverlayTimer = nil

        let selected = store.state.selection.flatMap { store.state.sessions[$0] }
        let startup = selected?.live?.agentStartup
        // Every visible pane but the boot pane: nothing to show. Cheap — `hide()` no-ops.
        for (id, pane) in panes where id != startup?.terminal {
            pane.chrome.setStartup(nil)
        }
        guard let selected, let startup, let pane = panes[startup.terminal] else { return }

        // Asked once per pass, before the phase: a pane already showing the agent's own UI needs
        // no spinner in any phase, and in the common case the answer arrives before `showDelay`
        // and the overlay never appears at all.
        let onScreen = StartupOverlayPolicy.agentIsOnScreen(host.inputModes(startup.terminal))

        switch StartupOverlayPolicy.phase(startedAt: startup.startedAt, now: now) {
        case .pending(let showAt):
            pane.chrome.setStartup(nil)
            armStartupOverlayTimer(at: showAt, now: now) { $0.applyStartupOverlay() }
        case .visible(let expiresAt):
            // The headline names the row's own agent. Left unset it says "Starting the agent…",
            // which is honest but is the one string TKZ-82 never reached.
            pane.chrome.startupOverlay.agentDisplayName =
                agents?.adapters[selected.agent]?.displayName ?? "the agent"
            pane.chrome.setStartup(onScreen ? nil : PaneStartupModel(command: startup.command))
            let next = StartupOverlayPolicy.nextLook(
                agentIsOnScreen: onScreen, deadline: expiresAt, now: now)
            armStartupOverlayTimer(at: next, now: now) { $0.applyStartupOverlay() }
        case .expired:
            // Nothing arrived in time. The store write goes through the timer rather than
            // happening inside this delivery: a change set that begets a change set is
            // tolerated by the store, but keeping the write off the delivery path is simpler
            // to reason about, and the cost is one run-loop turn.
            pane.chrome.setStartup(nil)
            let id = selected.id
            armStartupOverlayTimer(at: now, now: now) { $0.store.update { $0.endAgentStartup(id) } }
        }
    }

    /// Fires `body` when the caller's clock reaches `date`. The delay is measured from `now`,
    /// not from the wall clock: `applyStartupOverlay(now:)` is handed a date the tests move by
    /// hand, and a deadline taken against `Date()` would be off by however far they moved it.
    private func armStartupOverlayTimer(
        at date: Date, now: Date, _ body: @escaping @MainActor (MainWindowController) -> Void
    ) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + max(0, date.timeIntervalSince(now)))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.startupOverlayTimer = nil
                body(self)
            }
        }
        startupOverlayTimer = timer
        timer.resume()
    }

    /// Tints every visible pane's chrome from the store: header text, dot, badge, and the ring
    /// on the focused pane. A lone pane has no header (2c.1), like a lone tab has no strip.
    ///
    /// Cheap and idempotent: `PaneHeaderView.configure` no-ops on an equal model, so this runs on
    /// every delivery that touches the selected row without a cost worth measuring.
    private func applyPaneHeaders() {
        guard let id = store.state.selection, let session = store.state.sessions[id] else { return }
        let visible = session.visibleTerminalIDs
        let showHeaders = visible.count > 1
        for terminal in visible {
            guard let pane = panes[terminal] else { continue }
            pane.chrome.setHeaderVisible(showHeaders)
            guard let model = PaneHeaderAdapter.model(for: terminal, in: store.state, home: home)
            else { continue }
            pane.chrome.header.configure(model, theme: theme)
            pane.chrome.setFocused(model.isFocused)
        }
    }

    /// A pane's view and its collaborators, created once per terminal.
    private func makePane(_ id: TerminalID) -> PaneController {
        if let existing = panes[id] { return existing }
        let pane = PaneController(
            id: id, view: freeSharedView() ?? terminalViewFactory(id), theme: theme)
        panes[id] = pane
        // A click on the header is a click into the pane, as far as the keyboard is concerned.
        pane.chrome.header.onActivate = { [weak self] in
            guard let self else { return }
            self.store.update { $0.focusPane(id) }
            self.focusPane(id)
        }
        pane.chrome.header.onClose = { [weak self] in self?.closeTerminal(id) }

        guard let metal = pane.metalView, let host = host as? TerminalViewHost else { return pane }
        metal.inputDelegate = pane.input
        // Both transports address *this* pane. Routing by "the visible session" is what made the
        // unfocused pane's keystrokes land in the focused pane's shell.
        pane.input.writeInput = { [weak host] data in host?.writeInput(id, data) }
        pane.input.isFocusReportingEnabled = { [weak host] in
            host?.session(for: id)?.mode(1004) ?? false
        }
        pane.input.mouseHandler = pane.mouse
        pane.mouse.attach(to: metal)
        pane.mouse.sendBytes = { [weak host] bytes in host?.writeInput(id, Data(bytes)) }
        // ⌘-click on a path printed in this pane: resolved against this pane's directory and the
        // row's worktree, opened read-only in a tab of this row.
        pane.mouse.resolveFilePath = { [weak self] candidate in
            self?.resolveFilePath(candidate, in: id)
        }
        pane.mouse.openFile = { [weak self] url in self?.openFileTab(url, from: id) }
        // ⌘V with an image and no text: the Ctrl-V chord Claude Code reads the clipboard on, sent
        // through this pane's own key path so kitty vs legacy encoding is honoured.
        pane.mouse.pasteClipboardImage = { [weak input = pane.input] view in
            input?.sendClipboardImageChord(in: view) ?? false
        }
        // `onGridResize` is installed by `TerminalHost.show` on attach, not here: that is the one
        // place the view↔terminal pairing is known.
        return pane
    }

    /// The pre-built view while no live pane holds it; nil otherwise.
    ///
    /// "Free" is decided by the registry, not by `superview == nil`. `PaneContainerView.apply`
    /// removes the old root from its superview before it builds the new tree, and for a one-pane
    /// tab that root *is* this view — so at the moment a split asks for the new pane's view, the
    /// shared view is unparented but very much in use. Deciding by superview handed two panes one
    /// view: one `NSView` in both halves of the split, one input delegate for two shells, and both
    /// sessions attached to the one surface in turn — the "cloned prompt" of 2026-09-09.
    private func freeSharedView() -> NSView? {
        guard let sharedView, !panes.values.contains(where: { $0.view === sharedView }) else {
            return nil
        }
        return sharedView
    }

    /// Records a settled divider drag.
    ///
    /// Debounced for exactly the reason `recordSidebarWidthWhenSettled` is: an `NSSplitView`
    /// reports geometry continuously and mid-layout, and a value read on the notification is one
    /// nobody chose. `PaneSplitView` reports at mouse-up, so this is the second belt — a drag that
    /// ends inside a window resize still settles before it is written.
    private func recordRatioWhenSettled(leaf: TerminalID, levels: Int, ratio: Double) {
        guard !detail.paneContainer.isApplyingStoreState else { return }
        paneSettleTask?.cancel()
        paneSettleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.paneSettleTask = nil
            self.store.update { $0.setRatio(above: leaf, levels: levels, to: ratio) }
        }
    }

    /// Moves the keyboard to a pane, and records that it moved.
    ///
    /// The `layout` branch of `apply(_:)` deliberately passes `focusTerminal: false` so a click
    /// that moved focus is not fought by a re-assertion from the store. A command that moves focus
    /// without changing the tree's shape (⌥⌘-arrows) has to say so here, after its `store.update`;
    /// one that changes the shape gets it from `showSelectedTerminals`, once the rebuilt panes
    /// exist — a turn later than the command itself runs.
    func focusPane(_ id: TerminalID) {
        guard let pane = panes[id] else { return }
        isApplyingFocus = true
        window.makeFirstResponder(pane.view)
        isApplyingFocus = false
    }

    /// The view→store half: a click, a tab, anything that changed the first responder.
    func firstResponderChanged(to responder: NSResponder?) {
        guard !isApplyingFocus, let view = responder as? NSView,
            let pane = panes.values.first(where: { $0.view === view }),
            store.state.session(owning: pane.id)?.focusedTerminalID != pane.id
        else { return }
        store.update { $0.focusPane(pane.id) }
    }

    // MARK: Window lifecycle

    public func showWindow() {
        if store.state.windowFrame == nil { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        focusTerminalIfSessionShown()
    }

    /// Hangs up every session. `AppDelegate` calls this on terminate, and flushes the state file
    /// afterwards — `StateAutosaver` owns persistence now, not this class.
    public func shutdown() {
        sidebarSettleTask?.cancel()
        sidebarSettleTask = nil
        searchTask?.cancel()
        searchTask = nil
        recordSidebarWidth()
        noticeTimer?.cancel()
        noticeTimer = nil
        startupOverlayTimer?.cancel()
        startupOverlayTimer = nil
        snapshotTimer?.cancel()
        snapshotTimer = nil
        statusTickTimer?.cancel()
        statusTickTimer = nil
        git?.stop()
        update?.stop()
        eventPump?.cancel()
        eventPump = nil
        if let host = host as? TerminalViewHost {
            _ = host.snapshotAll()
            host.closeAll(signal: SIGHUP)
        }
        cheatSheet.stop()
        promptCard.dismiss()
        activityFeed.dismiss()
        changes.dismiss()
        rebaseSheet.dismiss()
        deleteWorktreeSheet.dismiss()
        deleteMergedWorktreesSheet.dismiss()
        settings.close()
        if let commandKeyMonitor {
            NSEvent.removeMonitor(commandKeyMonitor)
            self.commandKeyMonitor = nil
        }
    }

    public func windowDidResize(_ notification: Notification) { recordWindowFrame() }
    public func windowDidMove(_ notification: Notification) { recordWindowFrame() }

    /// The user is looking at the selected row again: the `attendedAt` half of the NEEDS YOU rule.
    /// Selecting a row already marks it attended; this covers coming back to the window with a row
    /// still selected.
    public func windowDidBecomeKey(_ notification: Notification) {
        guard let id = store.state.selection else { return }
        store.update { $0.markAttended(id) }
    }

    /// Drops a ⌘ we will never see released. ⌘-Tab away with the cheat sheet up and the release
    /// lands while another app is active, where no local monitor of ours runs — without this the
    /// card would still be there on return. `MouseController.focusDidChange` clears held mouse
    /// buttons for exactly the same reason.
    public func windowDidResignKey(_ notification: Notification) {
        cheatSheet.resignedKey()
    }

    /// The M3 coordinator, once `AppDelegate` has built it. Setting it routes the last-message
    /// popover at the *full* Stop text rather than the 4 KiB the store keeps.
    public var agents: AgentIntegration? {
        didSet {
            guard let agents else { return }
            // Sorted by `kind.rawValue` rather than left in dictionary order: the New-session
            // menu's row order must be stable across launches, not whatever `Dictionary` iteration
            // happens to produce this time.
            newSessionMenu.adapters = agents.adapters.values.sorted { $0.kind.rawValue < $1.kind.rawValue }
            // Against the *same* `PATH` the table above was gated on, never the default (this
            // process's own). Under a Finder launch those two differ completely, and a menu that
            // disagrees with the table says "No agents installed" about agents that are installed.
            // Read on every call, not captured once: a login-time probe that missed its deadline
            // is corrected later by `adoptSearchPath`, and a captured copy would keep the stale
            // launchd `PATH` (and "No agent installed") until the next relaunch.
            newSessionMenu.isAdapterInstalled = { [weak agents] adapter in
                adapter.isInstalled(path: agents?.searchPath)
            }
            // The launcher's own copy. It cannot be handed one at construction (`:508`) — the real
            // table needs the support directory, which only `AppDelegate` has — so this is the one
            // place it can be filled. Without it the launcher keeps its Claude-only default and a
            // non-Claude row gets no config-dir variable and cannot resume.
            launcher.adapters = agents.adapters
            sidebar.lastMessageProvider = { id in agents.lastMessage(for: id) }
            agents.isSessionAttended = { [weak self] id in self?.isSessionAttended(id) ?? false }
            // `claude -w` removes its worktree when the conversation ends, which is before the
            // shell exits — so the worktree list is re-read on the agent's exit, not only the shell's.
            agents.onAgentExited = { [weak self] id in self?.launcher.noteExit(id) }
            agents.onStop = { [weak self] id in self?.git?.sessionDidStop(id) }
            promptCard.summaryProvider = { id, done in
                // The last read first, so a reopened card never flashes "Loading…"; the fresh
                // read follows and only re-renders if something changed.
                if let cached = agents.cachedTranscriptSummary(for: id) { done(cached) }
                agents.loadTranscriptSummary(for: id, completion: done)
            }
            promptCard.transcriptPathProvider = { id in agents.transcriptPath(for: id) }
        }
    }

    /// The M4 coordinator, once `AppDelegate` has built it. Every delivered change set is forwarded
    /// to it so it can re-target watchers and refresh the selected row.
    public var git: GitIntegration? {
        didSet {
            guard let git else { return }
            git.onRebaseNotice = { [weak self] notice in self?.showNotice(notice, for: .seconds(8)) }
            git.onRebaseStateChange = { [weak self] in self?.updateStatusBar() }
            git.onRebaseFinished = { [weak self] id, _ in self?.rebaseSheet.rebaseFinished(for: id) }
            rebaseSheet.useFetchQueue(git.rebaseQueue)

            git.onDeleteWorktreeNotice = { [weak self] notice in self?.showNotice(notice, for: .seconds(8)) }
            git.onDeleteWorktreeStateChange = { [weak self] in self?.updateStatusBar() }
            // `id` is nil on the normal path -- the row was closed before the removal ran -- so
            // this usually only re-lists the repo's worktrees, which is what drops the `WT` badge
            // from any *other* row that pointed at the directory just removed.
            git.onDeleteWorktreeFinished = { [weak self] id, repoRoot, _ in
                guard let self else { return }
                if let id { self.deleteWorktreeSheet.deleteFinished(for: id) }
                self.launcher.refreshWorktrees(repoRoot: repoRoot)
            }
            git.onDeleteWorktreesFinished = { [weak self] _, roots in
                for root in roots { self?.launcher.refreshWorktrees(repoRoot: root) }
            }
            deleteWorktreeSheet.useGitQueue(git.rebaseQueue)
            deleteMergedWorktreesSheet.useGitQueue(git.rebaseQueue)
            git.start()
            agents?.onStop = { [weak git] id in git?.sessionDidStop(id) }
        }
    }

    /// The NEEDS YOU banner + ping, once `AppDelegate` has built it. The window lends it
    /// the "is the user looking at this row" check, and takes the banner click back as a reveal.
    public var attention: AttentionNotifier? {
        didSet {
            guard let attention else { return }
            attention.isSessionAttended = { [weak self] id in self?.isSessionAttended(id) ?? false }
            attention.onActivate = { [weak self] id in
                guard let self else { return }
                self.sidebar.reveal(id)
                self.showWindow()
            }
            // Once per process: the alternative is a switch that is on and an app that is silent.
            attention.onDenied = { [weak self] in
                self?.showNotice(
                    "Notifications are off for tkzmux in System Settings › Notifications",
                    for: .seconds(8))
            }
        }
    }

    /// The update-card coordinator, once `AppDelegate` has built it — only for a release
    /// build, or a dev build with `TKZMUX_UPDATE_URL`. The sidebar's card links route here, and
    /// "Restart to update" comes back as `restartForUpdate(installed:)`. Setting it is also what
    /// registers "Check for Updates…", so it must be set before `installMainMenu`.
    public var update: UpdateIntegration? {
        didSet {
            guard let update else { return }
            sidebar.onUpdateAction = { [weak update] action in update?.perform(action) }
            update.onRestartRequested = { [weak self] installed in self?.restartForUpdate(installed: installed) }
            update.start()
            dispatcher.setHandler(.checkForUpdates) { [weak self] in self?.checkForUpdates() }
            // One alert per question: a second click while the first check is out does nothing.
            dispatcher.setEnabled(.checkForUpdates) { [weak self] in self?.isCheckingForUpdates == false }
        }
    }

    /// A "Check for Updates…" is waiting on GitHub.
    private(set) var isCheckingForUpdates = false
    /// Tests answer the prompt instead of an `NSAlert`: returns the chosen button's action.
    var presentUpdatePrompt: ((UpdatePrompt) -> UpdateAction?)?

    /// "Check for Updates…": ask now, then say what came back — including the "up to date" and
    /// "unreachable" answers that the card never shows.
    func checkForUpdates() {
        guard let update, !isCheckingForUpdates else { return }
        isCheckingForUpdates = true
        showNotice("Checking for updates\u{2026}", for: .seconds(2))
        Task { @MainActor [weak self, weak update] in
            guard let update else { return }
            let result = await update.checkNow()
            guard let self else { return }
            self.isCheckingForUpdates = false
            let prompt = UpdatePrompt.make(
                result: result, running: update.checker.running, update: self.store.state.update)
            self.present(prompt) { [weak update] action in
                if let action { update?.perform(action) }
            }
        }
    }

    private func present(_ prompt: UpdatePrompt, then respond: @escaping (UpdateAction?) -> Void) {
        if let presentUpdatePrompt {
            respond(presentUpdatePrompt(prompt))
            return
        }
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        for button in prompt.buttons { alert.addButton(withTitle: button.title) }
        if prompt.buttons.count > 1 { alert.buttons.last?.keyEquivalent = "\u{1B}" }
        alert.beginSheetModal(for: window) { response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            respond(prompt.buttons.indices.contains(index) ? prompt.buttons[index].action : nil)
        }
    }

    /// The selected row, in a key window the user can actually see. `NSApp.isActive` alone is not
    /// enough — an occluded key window still counts as active.
    func isSessionAttended(_ id: SessionID) -> Bool {
        guard store.state.selection == id, window.isKeyWindow, NSApp?.isActive == true else { return false }
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    /// The whole last Stop message of the selected session, or nil.
    func lastMessageOfSelection() -> String? {
        guard let id = store.state.selection else { return nil }
        return agents?.lastMessage(for: id) ?? store.state.sessions[id]?.live?.lastStopMessage
    }

    /// ⇧⌘C.
    func copyLastMessage() {
        guard let text = lastMessageOfSelection(), !text.isEmpty else {
            let name = store.state.selectedSession
                .flatMap { agents?.adapters[$0.agent]?.displayName } ?? "the agent"
            showNotice("No message from \(name) yet", for: .seconds(2))
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showNotice("Copied the last message", for: .seconds(2))
    }

    /// Overrides the confirmation alert for "Remove Shell Integration". Tests set it.
    public var confirmRemoveShellIntegration: (() -> Bool)?

    /// Overrides the statusline consent sheet: gets the plan, returns true to install. Tests set
    /// it — a sheet needs a key window and a run loop.
    public var confirmInstallStatusline: ((StatuslineInstallPlan) -> Bool)?
    /// Overrides the confirmation for removing the statusline again.
    public var confirmRemoveStatusline: (() -> Bool)?

    /// Overrides the Codex hooks consent sheet (TKZ-87): gets the plan, returns true to install.
    /// Tests set it, exactly like ``confirmInstallStatusline`` — a sheet needs a key window and a
    /// run loop, neither of which a test process may create.
    public var confirmInstallCodexHooks: ((CodexHooksInstallPlan) -> Bool)?
    /// Overrides the confirmation for removing Codex's hooks again.
    public var confirmRemoveCodexHooks: (() -> Bool)?

    /// Overrides the rename sheet: gets the current title, returns the new one or `nil` for
    /// cancel. Tests set it — a sheet needs a key window and a run loop.
    public var renamePrompt: ((String) -> String?)?

    /// ⇧⌘R. Was in the menu since M2.4 with no handler behind it (GUI pass 2026-09-08, 5d).
    /// An empty answer clears the rename, so the derived title comes back.
    func renameSelectedSession() {
        guard let id = store.state.selection else { return }
        renameSession(id)
    }

    func renameSession(_ id: SessionID) {
        guard let session = store.state.sessions[id] else { return }
        let current = session.displayTitle
        if let renamePrompt {
            guard let answer = renamePrompt(current) else { return }
            store.update { $0.renameSession(id, title: answer) }
            return
        }
        let alert = NSAlert()
        alert.messageText = "Rename Session"
        alert.informativeText = "Leave it empty to go back to the automatic title."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = session.title ?? ""
        field.placeholderString = current
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let answer = field.stringValue
            self.store.update { $0.renameSession(id, title: answer) }
            self.focusTerminalIfSessionShown()
        }
    }

    func removeShellIntegration() {
        guard let agents else { return }
        let confirmed: Bool
        if let confirmRemoveShellIntegration {
            confirmed = confirmRemoveShellIntegration()
        } else {
            let alert = NSAlert()
            alert.messageText = "Remove shell integration?"
            alert.informativeText = "Deletes the agent shims and the zsh wrappers under Application Support. "
                + "New shells will not report to tkzmux until the app is relaunched. Sessions and the sidebar are kept."
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            confirmed = alert.runModal() == .alertFirstButtonReturn
        }
        guard confirmed else { return }
        do {
            try agents.removeShellIntegration()
            showNotice("Shell integration removed")
        } catch {
            logger.error("remove shell integration failed: \(String(describing: error), privacy: .public)")
            showNotice("Could not remove shell integration: \(error.localizedDescription)")
        }
    }

    // MARK: Status line integration

    /// The account the statusline commands act on: the selected row's, else the primary one.
    ///
    /// Status line integration is a Claude Code feature (it edits Claude's own `settings.json`),
    /// so the fallback is Claude's default account rather than whatever agent the selected row
    /// (if any) happens to run.
    private var statuslineAccountKey: String {
        if let session = store.state.selectedSession, store.state.accounts[session.accountKey] != nil {
            return session.accountKey
        }
        return Account.defaultKey(for: .claude)
    }

    /// Install or remove for the selected row's account, as one toggle — the form the tests and the
    /// automatic startup path use; the Settings window calls `offerStatusline` / `removeStatusline`
    /// per account directly. Installing edits the user's `settings.json`, which nothing else in
    /// tkzmux does, so it never happens without the sheet below.
    func statusLineIntegration() {
        guard let agents else { return }
        let key = statuslineAccountKey
        // `.stale` is installed too — a tkzmux statusline naming the wrong hook. The toggle has to
        // read it as on, or the one command that removes the integration would instead offer to
        // install it again.
        switch agents.statuslineProducer(accountKey: key) {
        case .tkzmux, .stale:
            removeStatusline(accountKey: key)
        case .none, .other:
            offerStatusline(accountKey: key, automatic: false)
        }
    }

    /// Puts the install to the user. `automatic` is the once-per-install offer made at startup; it
    /// stays silent when there is nothing to offer, whereas the menu command reports why.
    func offerStatusline(accountKey: String, automatic: Bool) {
        guard let agents else { return }
        let plan: StatuslineInstallPlan?
        do {
            plan = try agents.statuslinePlan(accountKey: accountKey)
        } catch {
            logger.error("statusline plan failed: \(String(describing: error), privacy: .public)")
            if !automatic { showNotice("Could not read settings.json for \(accountKey)") }
            return
        }
        guard let plan else { return }
        switch plan.producer {
        case .tkzmux, .stale: return  // Already ours; a stale hook is repaired at start, not offered.
        case .none, .other: break
        }

        if let confirmInstallStatusline {
            finishStatuslineOffer(confirmed: confirmInstallStatusline(plan), accountKey: accountKey)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Show usage and context in the status bar?"
        var body = "tkzmux needs its own status line command to read Claude Code's quota and "
            + "context usage — they are handed to the status line and never written to disk.\n\n"
            + "This changes statusLine in \(plan.settingsPath):\n\n"
        if let before = plan.before {
            body += "Now:\n\(before)\n\nAfter:\n\(plan.after)\n\n"
                + "Your current status line keeps running and its output is passed through "
                + "unchanged. Settings \u{203A} General puts it back exactly."
        } else {
            body += "After:\n\(plan.after)\n\n"
                + "Settings \u{203A} General removes it again."
        }
        alert.informativeText = body
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: "Not Now")
        // A sheet, never `runModal()`. The automatic offer is made one run-loop turn after
        // `applicationDidFinishLaunching`, and an app-modal loop *there* takes the run loop over
        // into `NSModalPanelRunLoopMode` while the window is still assembling: the alert is a free
        // -floating panel rather than something attached to the window, and every window behind it
        // is inert until it is answered — on the one launch that shows it, the app reads as hung
        // (reported 2026-09-09). A sheet is what this was always documented to be.
        alert.beginSheetModal(for: sheetParent) { [weak self] response in
            self?.finishStatuslineOffer(
                confirmed: response == .alertFirstButtonReturn, accountKey: accountKey)
        }
    }

    /// Records the answer and installs when it was yes. Split out so the sheet's completion and the
    /// synchronous test hook share one tail; nothing here runs until the user has actually replied,
    /// so quitting while the sheet is up leaves the offer un-made and it is put again next launch.
    private func finishStatuslineOffer(confirmed: Bool, accountKey: String) {
        guard let agents else { return }
        // Asked is asked: a decline is an answer, and the menu command stays available.
        store.update { $0.setStatuslineOffered(true) }
        guard confirmed else { return }
        do {
            try agents.installStatusline(accountKey: accountKey)
            showNotice("Status line installed \u{2014} usage appears within a few seconds")
        } catch {
            logger.error("statusline install failed: \(String(describing: error), privacy: .public)")
            showNotice("Could not install the status line: \(error.localizedDescription)")
        }
    }

    func removeStatusline(accountKey: String) {
        guard let agents else { return }
        let confirmed: Bool
        if let confirmRemoveStatusline {
            confirmed = confirmRemoveStatusline()
        } else {
            let alert = NSAlert()
            alert.messageText = "Remove the tkzmux status line?"
            alert.informativeText = "Puts back the statusLine you had before, exactly. "
                + "The Context, model and Usage segments go empty."
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            confirmed = alert.runModal() == .alertFirstButtonReturn
        }
        guard confirmed else { return }
        do {
            try agents.uninstallStatusline(accountKey: accountKey)
            showNotice("Status line removed")
        } catch {
            logger.error("statusline remove failed: \(String(describing: error), privacy: .public)")
            showNotice("Could not remove the status line: \(error.localizedDescription)")
        }
    }

    /// The one-time offer, made after `AgentIntegration.start()` rather than from `init` — a modal
    /// inside `init` blocks every window test, and the shim has to be installed before the command
    /// we write into settings.json exists on disk.
    func offerStatuslineIfNeeded() {
        guard let agents, !store.state.statuslineOffered else { return }
        let key = statuslineAccountKey
        guard agents.statuslineProducer(accountKey: key) != .tkzmux else {
            store.update { $0.setStatuslineOffered(true) }
            return
        }
        offerStatusline(accountKey: key, automatic: true)
    }

    // MARK: Codex hooks consent (TKZ-87)

    /// Called once a Codex launch has actually succeeded (`launch(_:)`) — a session starting is
    /// the moment the offer means something, unlike the statusline's once-at-startup check, which
    /// has no equivalent "an agent just started" event to wait for.
    ///
    /// Asked only when `detect` reports `.none` for that account: `.tkzmux`/`.stale` mean there is
    /// nothing to offer, and `.other` (some other tool's Codex hooks) is left for the Settings
    /// page rather than sprung on someone mid-launch. `hooksOffered` is one entry **per agent**,
    /// not per account (see its doc comment in `AppState`), so once any Codex account has been
    /// asked — accepted or declined — no later Codex account triggers this again, while another
    /// agent's own offer is unaffected.
    func offerCodexHooksIfNeeded(accountKey: String) {
        guard let agents, !store.state.hooksOffered.contains(.codex),
              let detection = agents.codexHooksDetection(accountKey: accountKey),
              detection.producer == .none
        else { return }
        offerCodexHooks(accountKey: accountKey)
    }

    /// Puts the Codex hooks install to the user. Mirrors ``offerStatusline(accountKey:automatic:)``
    /// in shape; the copy is different because Codex's own trust model changes what has to be
    /// said (see this controller's owning ticket) — installing is not enough on its own, and the
    /// wording says so rather than implying the toggle alone gets the row reporting status.
    private func offerCodexHooks(accountKey: String) {
        guard let agents else { return }
        let plan: CodexHooksInstallPlan?
        do {
            plan = try agents.codexHooksPlan(accountKey: accountKey)
        } catch {
            // Silent: this fires from a launch the user did not ask this question of, unlike the
            // menu command, which has something to report back to.
            logger.error("codex hooks plan failed: \(String(describing: error), privacy: .public)")
            return
        }
        guard let plan else { return }

        if let confirmInstallCodexHooks {
            finishCodexHooksOffer(confirmed: confirmInstallCodexHooks(plan), accountKey: accountKey)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Let tkzmux see Codex's status?"
        alert.informativeText = Self.codexHooksAlertBody(plan: plan)
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: "Not Now")
        // A sheet, never `runModal()` — see `offerStatusline`'s own comment on why: this can fire
        // from the same early-launch window a modal loop would hang against.
        alert.beginSheetModal(for: sheetParent) { [weak self] response in
            self?.finishCodexHooksOffer(
                confirmed: response == .alertFirstButtonReturn, accountKey: accountKey)
        }
    }

    /// The consent sheet's body, exactly what the real alert shows — split out of
    /// ``offerCodexHooks(accountKey:)`` so its wording can be asserted directly in a test process,
    /// where `NSAlert.beginSheetModal(for:)` never runs. Pure, over `plan` alone: no window, no
    /// store, so it renders identically whichever way it is reached.
    ///
    /// The two paragraphs after the diff exist for the two facts the ticket's own brief measured
    /// against a real logged-in codex-cli 0.155.0 and got wrong before that spike:
    ///
    ///   * installing `hooks.json` is not enough — Codex only runs a hook once its own `/hooks`
    ///     review has trusted it, and there is no bypass worth naming here, because the only one
    ///     that exists (`--dangerously-bypass-hook-trust`) disables trust for every hook of the
    ///     invocation, including hooks the user wrote themselves;
    ///   * a `config.toml` hook is not replaced by this install — Codex merges both files, so an
    ///     existing hook there keeps firing alongside tkzmux's own.
    static func codexHooksAlertBody(plan: CodexHooksInstallPlan) -> String {
        var body = "tkzmux needs its own hooks to know when Codex is working, needs you, or has "
            + "finished a turn.\n\nThis writes \(plan.hooksPath):\n\n"
        if let before = plan.before {
            body += "Now:\n\(before)\n\nAfter:\n\(plan.after)\n\n"
        } else {
            body += "After:\n\(plan.after)\n\n"
        }
        body += "Codex only runs a hook once you\u{2019}ve reviewed and trusted it yourself \u{2014} "
            + "run /hooks inside Codex and trust tkzmux\u{2019}s entries there. Until you do, this "
            + "row still updates from the transcript and from Codex\u{2019}s own notifications; it "
            + "just never shows \u{201C}working\u{201D}.\n\n"
        if plan.detection.configTomlHasHooks {
            body += "Your config.toml already has its own Codex hooks \u{2014} Codex runs both, "
                + "so those keep working alongside tkzmux\u{2019}s.\n\n"
        }
        body += "Settings \u{203A} General removes this again."
        return body
    }

    /// Records the answer and installs when it was yes — the Codex counterpart to
    /// `finishStatuslineOffer`. A decline is still an answer, so the flag is set either way.
    ///
    /// Recorded against `.codex` specifically: declining here must not silence the same question
    /// for a different agent that also installs its hooks into a file.
    private func finishCodexHooksOffer(confirmed: Bool, accountKey: String) {
        guard let agents else { return }
        store.update { $0.setHooksOffered(.codex) }
        guard confirmed else { return }
        do {
            try agents.installCodexHooks(accountKey: accountKey)
            showNotice("Codex hooks installed \u{2014} run /hooks in Codex to trust them")
        } catch {
            logger.error("codex hooks install failed: \(String(describing: error), privacy: .public)")
            showNotice("Could not install Codex's hooks: \(error.localizedDescription)")
        }
    }

    /// The Settings page's "Configure…" button (`SettingsRow.ID.hooks`) — a deliberate ask, so
    /// unlike ``offerCodexHooksIfNeeded(accountKey:)`` this ignores `codexHooksOffered` entirely
    /// and, like `offerStatusline(accountKey:automatic:false)`, only refuses when there is
    /// genuinely nothing to offer (already ours, or a stale install repaired at launch).
    func configureCodexHooks(accountKey: String) {
        guard let agents, let detection = agents.codexHooksDetection(accountKey: accountKey) else { return }
        switch detection.producer {
        case .tkzmux, .stale: return
        case .none, .other: offerCodexHooks(accountKey: accountKey)
        }
    }

    /// The Settings page's "Remove…" button once hooks are installed — the Codex counterpart to
    /// `removeStatusline`.
    func removeCodexHooks(accountKey: String) {
        guard let agents else { return }
        let confirmed: Bool
        if let confirmRemoveCodexHooks {
            confirmed = confirmRemoveCodexHooks()
        } else {
            let alert = NSAlert()
            alert.messageText = "Remove the tkzmux Codex hooks?"
            alert.informativeText = "Puts back the hooks.json you had before, exactly."
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            confirmed = alert.runModal() == .alertFirstButtonReturn
        }
        guard confirmed else { return }
        do {
            try agents.uninstallCodexHooks(accountKey: accountKey)
            showNotice("Codex hooks removed")
        } catch {
            logger.error("codex hooks remove failed: \(String(describing: error), privacy: .public)")
            showNotice("Could not remove Codex's hooks: \(error.localizedDescription)")
        }
    }

    private func recordWindowFrame() {
        guard !isApplyingStoreFrame else { return }
        let frame = window.frame
        guard store.state.windowFrame != frame else { return }
        store.update { $0.windowFrame = frame }
    }

    // MARK: Change-set dispatch

    private func apply(_ change: ChangeSet) {
        // First: a delivery that carries both should re-tint before it re-selects, so the new
        // selection is drawn once, in the new theme.
        if change.theme { setTheme(Theme.preset(store.state.themePreset)) }
        if change.terminalFont {
            (host as? TerminalViewHost)?.setTerminalFontSize(store.state.terminalFontSize)
        }
        if change.selection {
            applySelection(focusTerminal: true)
            updateToolbarTitle()
            // The card is about one row; another row is a different question. The changes
            // viewer likewise, and the rebase sheet.
            promptCard.dismiss()
            changes.dismiss()
            rebaseSheet.dismiss()
            deleteWorktreeSheet.dismiss()
            deleteMergedWorktreesSheet.dismiss()
        }
        // The sheet's Rebase button follows the row's Claude status (off while working).
        if let id = rebaseSheet.sessionID, change.sessions.contains(id) {
            rebaseSheet.setClaudeWorking(store.state.sessions[id]?.status == .working)
        }
        // The delete sheet's buttons follow the same rule. It is also the one sheet that can be
        // up for a row that leaves by another route (its shell exited), since it is opened from
        // the sidebar for a row that need not be selected -- so it checks for that too.
        if let id = deleteWorktreeSheet.sessionID {
            if store.state.sessions[id] == nil {
                deleteWorktreeSheet.dismiss()
            } else if change.sessions.contains(id) {
                deleteWorktreeSheet.setClaudeWorking(store.state.sessions[id]?.status == .working)
            }
        }
        if change.chrome {
            applySidebarVisible(store.state.sidebarVisible)
            applySidebarWidth()
            applyWindowFrame()
        }
        if change.structure || change.selection {
            newSessionMenu.configureForSelection(state: store.state)
        }
        // The pane tree changed: a split, a close, a tab switch, a zoom — or only its focus or a
        // ratio, which the container absorbs without rebuilding. `focusTerminal: false` on purpose:
        // a click that moved focus wrote it to the store, and re-asserting `makeFirstResponder`
        // from here would fight the click that caused it. A genuine rebuild restores the keyboard
        // itself, in `showSelectedTerminals`.
        if let selected = store.state.selection, change.layout.contains(selected) {
            applySelection(focusTerminal: false)
        }
        // A pane can gain a shell *without* the tree changing shape, and then nothing above would
        // attach it: `SessionLauncher.addTerminal` splits first and opens second, so the split's
        // layout delivery arrives while the new pane still has no pty, and the update that follows
        // the spawn only carries live state. The same is true of a lazy per-tab restore. So:
        // whenever the selected row has a visible pane the host holds but has not attached,
        // re-attach. Two set lookups per delivery, and it self-heals every one of those paths.
        if let selected = store.state.selection, let session = store.state.sessions[selected],
            session.visibleTerminalIDs.contains(where: {
                host.contains($0) && !host.visibleTerminalIDs.contains($0)
            })
        {
            showSelectedTerminals()
        }
        let selected = store.state.selection
        if change.selection || change.usage || (selected.map(change.touches) ?? false) {
            updateStatusBar()
            updateToolbarTitle()
        }
        // ▶ Run: re-read the manifests when the selection moves (a project edited while another
        // row was on screen); otherwise only redraw from the cache, since `touches` fires on every
        // port scan. A group change is the remembered command moving.
        if change.selection {
            updateRunButton(refresh: true)
        } else if let selected, change.touches(selected)
            || store.state.sessions[selected].map({ change.groups.contains($0.groupID) }) == true
        {
            updateRunButton()
        }
        // The headers read live state (a pane's cwd, the row's status) and focus, none of which
        // rebuilds the tree, so they are re-tinted here rather than only in `applyPaneTree`.
        if change.selection || (selected.map(change.touches) ?? false) {
            applyPaneHeaders()
            applyStartupOverlay()
        }
        // The viewer re-reads when its row's git numbers moved — FSEvents, already debounced by
        // `GitStatusService`, arriving here as a new `GitSummary`.
        if let id = changes.sessionID, change.touches(id) {
            changes.gitSummaryChanged(store.state.sessions[id]?.git)
        }
        git?.apply(change)
    }

    /// The divider position — the width of whichever child of the split view contains the sidebar.
    ///
    /// This is the quantity `setPosition` takes, and once the seeding constraint is retired
    /// `setPosition` is the only thing that places the sidebar, so recording and restoring it is a
    /// fixed point. Measured by walking up from the sidebar view, because the near-misses all
    /// drift: while the sidebar was a `sidebarWithViewController:` item its own view was 8 pt
    /// narrower than the column (the macOS 26 glass-container inset), so mixing the two lost or
    /// gained 8 pt on every launch; and neither `subviews.first` nor `arrangedSubviews.first` is
    /// the sidebar at all — the split view's children are not in visual order and the *detail*
    /// wrapper comes first, which recorded 852 pt. With today's plain item the walk stops at the
    /// sidebar view itself, and the two numbers agree.
    var sidebarWidthForRestore: CGFloat {
        let splitView = splitViewController.splitView
        var view: NSView? = sidebar.view
        while let current = view, current.superview !== splitView { view = current.superview }
        return view?.frame.width ?? sidebar.view.frame.width
    }

    /// Records the sidebar's width once it has stopped moving.
    ///
    /// The quiet period is the whole trick. `splitViewDidResizeSubviews` fires continuously during
    /// a drag and repeatedly during assembly, always mid-layout, and the sidebar measurably passes
    /// through its 240 pt minimum on the way to 300 — so reading on the notification, or one
    /// run-loop turn later, records a number nobody chose. Because the store then drives the width,
    /// one such transient pinned the sidebar at its minimum on every launch. Waiting for the
    /// movement to *stop* reads the settled value in both cases: 300 at launch, and whatever the
    /// user let go of at the end of a drag.
    private func recordSidebarWidthWhenSettled() {
        sidebarSettleTask?.cancel()
        sidebarSettleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.sidebarSettleTask = nil
            self.recordSidebarWidth()
        }
    }

    /// Reads the sidebar's width into the store. Debounced by `recordSidebarWidthWhenSettled()`,
    /// and called directly from ``shutdown()`` so a quit never races the settle.
    func recordSidebarWidth() {
        let width = sidebarWidthForRestore
        guard width > 0, abs((store.state.sidebarWidth ?? -1) - width) > 0.5 else { return }
        store.update { $0.sidebarWidth = width }
    }

    /// Applies a width that came from the *store* — a restore from `state.json`, or the settled
    /// read after a drag.
    ///
    /// It fires only when that value actually changed since the last time this controller placed
    /// the divider. Re-placing it on every `chrome` delivery is what made a drag snap back the
    /// moment anything else in the store moved: the user had dragged to 380, the store still said
    /// 300, and the next unrelated delivery pushed the divider back. `lastAppliedSidebarWidth` is
    /// the guard, and it is why the store must learn about a drag promptly rather than at quit.
    private func applySidebarWidth(force: Bool = false) {
        // Never while collapsed: `setPosition` re-expands the sidebar, the split view reports the
        // re-expansion back, and ⌘B would immediately undo itself.
        guard store.state.sidebarVisible else { return }
        let width = restoredSidebarWidth
        guard force || lastAppliedSidebarWidth != width else { return }
        lastAppliedSidebarWidth = width
        splitViewController.applyWidth {
            splitViewController.splitView.setPosition(width, ofDividerAt: 0)
        }
    }

    private func applyWindowFrame() {
        guard let frame = store.state.windowFrame, window.frame != frame else { return }
        isApplyingStoreFrame = true
        window.setFrame(frame, display: true)
        isApplyingStoreFrame = false
    }

    // MARK: Selection

    /// Attaches the renderer to the selection and moves the focus with it.
    ///
    /// The empty state is a sibling of the terminal view rather than a replacement for it, so
    /// showing and hiding it costs a `hidden` flip and never rebuilds the surface.
    func applySelection(focusTerminal: Bool) {
        let id = store.state.selection
        showSelectedTerminals()
        // M5.2: a selected row the host has nothing for — restored from `state.json`, never shown
        // in this run — gets its old screen and a fresh prompt now, lazily, on first show. A row
        // hung up with ⌘W is *not* this case: the host still holds its grid, so it stays dead
        // under the scrim until the user resumes it.
        if let id, host.visibleTerminalIDs.isEmpty, store.state.sessions[id]?.live == nil {
            switch launcher.reopen(id) {
            case .success:
                lastReopenFailure = nil
                showSelectedTerminals()
            case .failure(let failure):
                lastReopenFailure = failure
                showNotice(Self.reopenFailureNotice(failure))
            }
        }
        // A row that *is* running but whose active tab was never opened this run — the user just
        // switched to a background tab. `reopen` above deliberately only spawns the active tab's
        // panes, and it will not run at all here because `live != nil`, so the lazy restore needs
        // its own trigger. `selectTab` changes the tree's shape, so the `layout` bucket brings us
        // back through here.
        if let id, let session = store.state.sessions[id], session.live != nil {
            let missing = session.activeTabValue.terminalIDs.filter { !host.contains($0) }
            if !missing.isEmpty {
                for terminal in missing { _ = launcher.reopenTerminal(terminal) }
                showSelectedTerminals()
            }
        }
        // Visibility follows the *host*, not the selection. From M5.1 a restored row exists in the
        // store with no terminal behind it, and showing the surface for one draws an empty black
        // rectangle where the empty state belongs.
        let hasSurface = !host.visibleTerminalIDs.isEmpty
        // Unhide before hiding. Hiding *any* view makes AppKit re-validate the first responder and
        // drop one that sits under a hidden ancestor — so while the container is still hidden from
        // a no-surface state, hiding the empty state first would take the keyboard away from the
        // pane `showSelectedTerminals` just gave it to.
        detail.paneContainer.isHidden = !hasSurface
        detail.emptyState.isHidden = hasSurface
        detail.emptyStateMessage = emptyStateMessage(selection: id)
        if hasSurface, focusTerminal { focusTerminalIfSessionShown() }
    }

    /// Builds the pane tree and attaches every pane of it that has a shell.
    ///
    /// The two halves are one call because their order is load-bearing: the container must lay out
    /// before the host attaches, or a pane's `gridSizeForBounds()` is measured at zero.
    private func showSelectedTerminals() {
        let rebuilt = applyPaneTree()
        guard let id = store.state.selection, let session = store.state.sessions[id] else {
            host.show([:])
            return
        }
        var attachments: [TerminalID: any TerminalPaneSurface] = [:]
        for terminal in session.visibleTerminalIDs where host.contains(terminal) {
            guard let surface = panes[terminal]?.metalView as (any TerminalPaneSurface)?
                ?? panes[terminal]?.view as? any TerminalPaneSurface
                ?? detail.paneContainer.contentView(for: terminal) as? any TerminalPaneSurface
            else { continue }
            attachments[terminal] = surface
        }
        host.show(attachments)

        // A rebuild takes every pane view out of the window and back, and AppKit resets the first
        // responder when the view holding it leaves. Nothing else puts it back: the `layout`
        // branch applies selection with `focusTerminal: false`, and the command that caused the
        // rebuild ran a turn ago, before the pane it would have focused existed. So when the
        // rebuild left the keyboard with nobody — the window itself — give it to the pane the
        // store says has it. A live responder elsewhere (the sidebar's field editor) is left alone.
        if rebuilt, window.firstResponder == nil || window.firstResponder === window {
            focusPane(session.focusedTerminalID)
        }
    }

    private func emptyStateMessage(selection: SessionID?) -> String {
        guard selection != nil else { return EmptyStateView.noSelectionMessage }
        if case .missingDirectory(let path)? = lastReopenFailure {
            return EmptyStateView.missingDirectoryMessage(path)
        }
        return EmptyStateView.notRunningMessage
    }

    static func reopenFailureNotice(_ failure: SessionLauncher.Failure) -> String {
        switch failure {
        case .missingDirectory(let path): "Can\u{2019}t reopen: \(path) is missing"
        case .spawnFailed(let reason): "Can\u{2019}t reopen: \(reason)"
        case .unknownSession: "Can\u{2019}t reopen: unknown session"
        }
    }

    /// The one place that decides the terminal has the keyboard. Without it a selected session
    /// renders and swallows nothing.
    func focusTerminalIfSessionShown() {
        guard !host.visibleTerminalIDs.isEmpty else { return }
        if let id = store.state.selection.flatMap({ store.state.sessions[$0]?.focusedTerminalID }),
            panes[id] != nil
        {
            focusPane(id)
        } else {
            window.makeFirstResponder(terminalView)
        }
    }

    // MARK: Derived chrome

    func updateToolbarTitle() {
        guard let session = store.state.selectedSession else {
            toolbarController.setTitle(session: "No session", group: nil)
            return
        }
        toolbarController.setTitle(
            session: session.displayTitle,
            group: store.state.groups[session.groupID]?.name)
    }

    // MARK: ▶ Run

    /// Where the selected row's ▶ Run detects and runs: its own checkout. Git's toplevel is a
    /// worktree's own directory, so a worktree row never runs in the main checkout.
    func runDirectory(for id: SessionID) -> String? {
        store.state.sessions[id]?.runDirectory(gitToplevel: git?.service.repoInfo(for: id)?.toplevel)
    }

    /// The tasks detected in one directory — the one the button is showing. Re-read on selection
    /// changes and when the ▾ menu opens; every other refresh (they come with each port scan and
    /// status flip) reuses it.
    private var runTaskCache: (directory: String, tasks: [RunTask])?

    private func runTasks(in directory: String, refresh: Bool) -> [RunTask] {
        if !refresh, let runTaskCache, runTaskCache.directory == directory { return runTaskCache.tasks }
        let tasks = RunTaskDetector.detect(
            inDirectory: Paths.expandingTilde(directory, home: NSHomeDirectory()))
        runTaskCache = (directory, tasks)
        return tasks
    }

    /// The button for the selected row, or `nil` (hidden) for a row with no shell to run in yet.
    func runButtonModel(refresh: Bool = false) -> RunButtonModel? {
        guard let id = store.state.selection, let session = store.state.sessions[id],
            session.live != nil, let directory = runDirectory(for: id)
        else { return nil }
        let tasks = runTasks(in: directory, refresh: refresh)
        let remembered = store.state.rememberedRunCommand(for: id)
        let runPane = session.live?.runPane
        return RunButtonModel(
            command: RunTaskDetector.bestGuess(in: tasks, remembered: remembered),
            running: runPane?.running == true ? runPane?.command : nil,
            remembered: remembered,
            tasks: tasks)
    }

    func updateRunButton(refresh: Bool = false) {
        toolbarController.setRun(runButtonModel(refresh: refresh))
    }

    /// ▶ / ■ / ⌃⌘R: stop the row's dev server while it runs, else run what the button names — and
    /// with nothing to name, ask for a command.
    func toggleDevServer() {
        guard let id = store.state.selection, let session = store.state.sessions[id],
            session.live != nil
        else { return }
        if session.live?.runPane?.running == true {
            launcher.stopDevServer(id)
            return
        }
        guard let command = runButtonModel()?.command else {
            chooseCustomRunCommand()
            return
        }
        runDevServer(command, for: id)
    }

    /// Runs `command` for `id` in its own checkout. `remember` is set for a choice the user made
    /// (a ▾ task, a custom command): that choice becomes the group's ▶ from then on.
    func runDevServer(_ command: String, for id: SessionID, remember: Bool = false) {
        guard let directory = runDirectory(for: id) else { return }
        if remember { store.update { $0.rememberRunCommand(command, for: id) } }
        // No explicit re-attach: the store delivery that records the run pane brings the pane's
        // new shell on screen through `apply`'s "held but not attached" check — a split and an
        // in-place respawn alike.
        if case .failure(let failure) = launcher.runDevServer(command, in: directory, for: id) {
            showNotice(Self.runFailureNotice(failure))
        }
    }

    static func runFailureNotice(_ failure: SessionLauncher.Failure) -> String {
        switch failure {
        case .missingDirectory(let path): "Can\u{2019}t run: \(path) is missing"
        case .spawnFailed(let reason): "Can\u{2019}t run: \(reason)"
        case .unknownSession: "Can\u{2019}t run: the session has no shell yet"
        }
    }

    /// Overrides the Custom Command sheet: gets the current command, returns the new one or `nil`
    /// for cancel. Tests set it — a sheet needs a key window and a run loop.
    public var runCommandPrompt: ((String?) -> String?)?

    /// ▾ → Custom Command…: ask for a command line, then run it and remember it for the group.
    func chooseCustomRunCommand() {
        guard let id = store.state.selection, let directory = runDirectory(for: id) else { return }
        let current = store.state.rememberedRunCommand(for: id) ?? runButtonModel()?.command
        let accept: (String) -> Void = { [weak self] answer in
            let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let self, !trimmed.isEmpty else { return }
            runDevServer(trimmed, for: id, remember: true)
        }
        if let runCommandPrompt {
            if let answer = runCommandPrompt(current) { accept(answer) }
            return
        }
        let alert = NSAlert()
        alert.messageText = "Run Command"
        alert.informativeText = "Runs in \((directory as NSString).abbreviatingWithTildeInPath) "
            + "and is remembered for every session of this repo."
        alert.addButton(withTitle: "Run")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = current ?? ""
        field.placeholderString = "pnpm dev"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            accept(field.stringValue)
        }
    }

    func updateStatusBar() {
        var model = Self.statusModel(for: store.state)
        model.notice = transientNotice
        // Process state, like the notice: a rebase in flight is the coordinator's to know, not
        // the store's, so `statusModel` stays a pure function of persisted state.
        if let id = store.state.selection, git?.isRebasing(id) == true { model.isRebasing = true }
        statusBar.model = model
    }

    /// Shows a message in the status strip for a while, then puts the session's data back.
    /// `AppDelegate` uses it for the `state.json` recovery notices (M5.1); the notice must be
    /// non-modal and the 30 pt strip is the only one the app has.
    public func showNotice(_ message: String, for duration: Duration = .seconds(10)) {
        transientNotice = message
        updateStatusBar()
        noticeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1e18
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.transientNotice = nil
                self.noticeTimer = nil
                self.updateStatusBar()
            }
        }
        noticeTimer = timer
        timer.resume()
    }

    /// `Session` → `StatusBarModel`. Pure, so the mapping is a test rather than a screenshot.
    /// Every field is `nil` when it is unknown; the strip drops a `nil` segment *and* its
    /// separator (see `StatusBarView.items`).
    static func statusModel(for state: AppState, now: Date = Date()) -> StatusBarModel {
        guard let session = state.selectedSession else { return .empty }
        let git = session.git
        let sidecar = session.live?.context
        let usage = state.usage(for: session)

        var model = StatusBarModel()
        model.branch = git?.branch
        model.isWorktree = (session.isWorktree || git?.isWorktree == true) ? true : nil
        if model.isWorktree == true, let path = session.worktreePath, !path.isEmpty {
            model.worktreeName = Session.title(forPath: path)
        }
        model.modelName = sidecar?.model?.displayName
        if let running = session.live?.runningSubagents, !running.isEmpty {
            model.runningAgents = running.count
            model.runningAgentsTooltip = Self.runningAgentsTooltip(for: running)
        }
        // Gated on the observation, not the stored list: the list is only as fresh as the last
        // `Stop`, while the descriptor flips back to idle the moment the last shell exits.
        if session.live?.observation?.activity == .backgroundShell {
            let shells = session.live?.backgroundShells ?? []
            model.runningShells = shells.count
            model.runningShellsTooltip = Self.runningShellsTooltip(for: shells)
        }
        model.diffAdded = git.map(\.insertions)
        model.diffRemoved = git.map(\.deletions)
        model.diffFiles = git.map(\.changedFiles)
        // The chips' tooltip names the chord that does the same thing, override and all.
        model.changesShortcut = ShortcutsTable.resolved(state: state)[.showChanges]?.displayString
        // No upstream is a *state*, not an absence: the strip draws `↑– ↓–` dimmed instead of the
        // `↑0 ↓0` that would claim the branch is in sync with a remote it does not have.
        model.upstream = git?.upstream
        model.upstreamMissing = git != nil && git?.upstream == nil
        if git?.upstream != nil {
            model.ahead = git.map(\.ahead)
            model.behind = git.map(\.behind)
        }
        // The `⤿ 7 behind main` chip (design 5a/5b): drawn by the strip only while `behindBase > 0`.
        model.baseBranch = git?.baseBranch
        model.behindBase = git?.behindBase
        model.rebaseShortcut = ShortcutsTable.resolved(state: state)[.rebaseOntoBase]?.displayString
        // Sidecar first, `gh` second. `GitStatusService` owns
        // `GitSummary.pr` and has already merged whatever `PRLookup` found, so the sidecar only
        // wins where nothing was looked up.
        model.pullRequest = git?.pr ?? sidecar?.pr
        let ports = session.live?.ports ?? []
        model.ports = ports.isEmpty ? nil : ports
        model.portOwners = session.live?.portOwners ?? [:]
        model.contextPercent = sidecar?.contextUsedPercentage.map { Int($0.rounded()) }
        // 2c.1 stacks the five-hour session window over the rolling seven-day one. They come
        // from the same sidecar document and either may be missing on its own.
        model.sessionUsage = Self.quota(usage?.fiveHour, now: now)
        model.weeklyUsage = Self.quota(usage?.sevenDay, now: now)
        model.usageTooltip = usageTooltip(for: state)
        // Same two gates `SidebarRowAdapter.spendBadge(for:in:)` checks (design: enable/disable,
        // all sessions and per session) — checked here too rather than shared, since this is a
        // `Session`+flag combination and that one is a `Session`+`AppState` combination.
        let spendEnabled = state.showSessionSpend && session.spendTrackingDisabled != true
        model.spendUSD = spendEnabled ? session.live?.usage?.totalCostUSD : nil
        model.spendTooltip = spendEnabled ? Self.spendTooltip(for: session.live?.usage) : nil
        return model
    }

    /// A heading, then one line per running sub-agent, oldest first: its description where the
    /// agent gave one, its type in parentheses where known.
    static func runningAgentsTooltip(for running: [String: RunningSubagent]) -> String {
        let count = running.count
        let heading = "\(count) sub-agent\(count == 1 ? "" : "s") still running"
        let lines = running.values
            .sorted { ($0.startedAt, $0.info.id) < ($1.startedAt, $1.info.id) }
            .map { entry -> String in
                let type = entry.info.type.flatMap { $0.isEmpty ? nil : $0 }
                guard let description = entry.info.description, !description.isEmpty else {
                    return "• " + (type ?? "agent")
                }
                return "• " + description + (type.map { " (\($0))" } ?? "")
            }
        return ([heading] + lines).joined(separator: "\n")
    }

    /// A heading, then one line per background shell in the agent's own order: its description
    /// where it gave one, else the command.
    static func runningShellsTooltip(for shells: [BackgroundShellInfo]) -> String {
        guard !shells.isEmpty else { return "A background shell is still running" }
        let count = shells.count
        let heading = "\(count) background shell\(count == 1 ? "" : "s") still running"
        let lines = shells.map { shell -> String in
            let description = shell.description.flatMap { $0.isEmpty ? nil : $0 }
            let command = shell.command.flatMap { $0.isEmpty ? nil : $0 }
            return "• " + (description ?? command ?? "shell")
        }
        return ([heading] + lines).joined(separator: "\n")
    }

    /// One line per model this session has used: tokens, and `$` where the model is priced.
    /// `nil` when there is nothing parsed yet.
    static func spendTooltip(for usage: SessionUsage?) -> String? {
        guard let usage, !usage.perModel.isEmpty else { return nil }
        let lines = usage.perModel.map { model -> String in
            let tokens = "\(model.inputTokens) in · \(model.outputTokens) out"
                + " · \(model.cacheReadTokens) cache read · \(model.cacheCreationTokens) cache write"
            let cost = model.costUSD.map { " — \(StatusBarModel.formatUSD($0))" } ?? " — unpriced"
            return "\(model.modelId): \(tokens)\(cost)"
        }
        return lines.joined(separator: "\n")
    }

    /// One `UsageWindow` as the strip wants it. A reset already in the past carries no countdown:
    /// the sidecar keeps publishing the stale window until Claude Code next writes, and
    /// `resets 0s` would read as a live fact rather than as a file nobody has touched.
    static func quota(_ window: UsageWindow?, now: Date) -> StatusBarModel.UsageQuota? {
        guard let window else { return nil }
        var quota = StatusBarModel.UsageQuota(percent: Int(window.usedPercentage.rounded()))
        if let resetsAt = window.resetsAt, resetsAt > now {
            quota.resetsIn = .seconds(Int(resetsAt.timeIntervalSince(now)))
            quota.resetsAtText = Self.resetsAtFormatter.string(from: resetsAt)
        }
        return quota
    }

    /// `2026-09-12 08:00`, fixed and locale-independent: the tooltip must read the same on any
    /// machine, and the model's contract is that it renders to fixed pixels.
    static let resetsAtFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    /// One line per account with a seven-day window — the ticket asks the usage badge's tooltip to
    /// show *both* accounts' windows, because the percentage on the strip belongs to whichever
    /// account the selected row runs under and the user runs more than one.
    ///
    /// Naming follows the same precedence as everywhere else: the name a human configured in
    /// `dash-accounts.json` first, then the one the usage file generated, then the bare key. The
    /// sidebar chip is derived from `Account.label`, so preferring the usage file's name here
    /// would let the strip and the chip call one account two things.
    static func usageTooltip(for state: AppState) -> String? {
        let lines = state.usage.values
            .sorted { $0.accountKey < $1.accountKey }
            .compactMap { snapshot -> String? in
                guard let window = snapshot.sevenDay else { return nil }
                let account = state.accounts[snapshot.accountKey]
                let configured = account.flatMap { $0.label == $0.key ? nil : $0.label }
                let name = configured ?? snapshot.label ?? account?.label ?? snapshot.accountKey
                return "\(name): \(Int(window.usedPercentage.rounded()))% of the seven-day quota"
            }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: Sidebar visibility

    func applySidebarVisible(_ visible: Bool) {
        let changed = splitViewController.applyCollapsed(!visible)
        // Only when the sidebar actually re-expanded. Unconditionally re-placing the divider on
        // every `chrome` delivery threw away whatever width the user had dragged to, because this
        // runs for a shortcut edit or a window move just as much as for ⌘B.
        if visible, changed {
            splitViewController.applyWidth {
                splitViewController.splitView.setPosition(restoredSidebarWidth, ofDividerAt: 0)
            }
        }
    }

    /// ⌘B.
    public func toggleSidebar() {
        store.update { $0.setSidebarVisible(!$0.sidebarVisible) }
    }

    // MARK: Commands

    /// ⌘N, the per-group ＋, a group's context menu and the palette's group rows — the group-scoped
    /// new-session menu. A group with no repo skips the menu and goes straight to the folder picker
    /// (``presentSetRepoAndStartPanel(for:)``): every `claude` row on its menu would be disabled.
    ///
    /// The menu drops from the group's sidebar row when there is one to drop from, and from under
    /// the title bar otherwise (⌘N with the sidebar hidden, or no group at all).
    public func presentNewSessionMenu(for groupID: GroupID? = nil) {
        let group = groupID ?? store.state.selectedSession?.groupID
        if let group, store.state.groups[group]?.repoRoot == nil {
            presentSetRepoAndStartPanel(for: group)
            return
        }
        newSessionMenu.configure(state: store.state, groupID: group)
        popUpNewSessionMenu(near: group)
    }

    private func popUpNewSessionMenu(near groupID: GroupID?) {
        if let groupID, store.state.sidebarVisible, let anchor = sidebar.rowRect(forGroup: groupID) {
            // The outline is flipped, so `maxY` is the row's bottom edge on screen.
            let point = NSPoint(x: anchor.rect.minX, y: anchor.rect.maxY)
            newSessionMenu.menu.popUp(positioning: nil, at: point, in: anchor.view)
            return
        }
        guard let contentView = window.contentView else { return }
        let point = NSPoint(x: 16, y: contentView.bounds.height - 8)
        newSessionMenu.menu.popUp(positioning: nil, at: point, in: contentView)
    }

    /// ⌘F — the search overlay (design 2c.6), hung from the window's top-right corner. Since the
    /// 2026-09-20 GUI pass this is the only way in: the toolbar no longer carries a field, and the
    /// overlay owns the caret itself.
    public func beginSearch() {
        palette.presentSearch(over: window, state: store.state)
    }

    /// ⇧⌘P (and ⌘P's fallback).
    public func presentPalette(mode: PaletteDataSource.Mode = .all) {
        palette.present(state: store.state, mode: mode, over: window)
    }

    /// Routes a palette hit. Sessions and groups select; a command row carries a bare
    /// `ShortcutAction` id (see `PaletteDataSource.item(for:shortcut:)`), which is exactly what the
    /// menu dispatches on — one vocabulary for both. The overlay's own rows (design 2c.6) land on
    /// the session the hit belongs to.
    ///
    /// `perform`'s `false` is not handled here because a command row cannot outlive its handler:
    /// the rows are built from `CommandPaletteController.performableCommands`, which is the
    /// dispatcher's own set, and nothing removes a handler once registered.
    func activate(_ activation: PaletteActivation) {
        switch activation {
        case .result(let result):
            let item = result.item
            switch item.kind {
            case .session:
                if let id = item.sessionID { store.update { $0.select(id) } }
            case .group:
                if let id = item.groupID { presentNewSessionMenu(for: id) }
            case .command:
                dispatcher.perform(ShortcutAction(item.actionID))
            }
        case .transcript(let hit):
            // 2c.6: "↵ jumps into the transcript at the hit". There is no transcript view and the
            // terminal's scrollback is not the conversation, so the honest jump is: select the
            // session, then put the matching turn on screen in the 2c.5 card.
            store.update { $0.select(hit.sessionID) }
            showTranscriptHit(hit)
        case .file(let hit):
            store.update { $0.select(hit.sessionID) }
        case .action(let action):
            perform(action)
        case .showMore:
            break  // handled inside the palette; it never reaches here
        }
    }

    /// 2c.6's Actions row: start a session in the named group with the typed text as its first
    /// prompt. `Launch.command` is a command line, so the prompt is simply the agent's argument —
    /// the account's own agent's, by way of its adapter. No adapter registered for that agent means
    /// there is nobody to turn a prompt into a command line, so the action does nothing rather than
    /// guess at one.
    private func perform(_ action: SearchAction) {
        guard let groupID = action.groupID else { return }
        newSessionMenu.configure(state: store.state, groupID: groupID)
        guard var launch = newSessionMenu.repoRootLaunch() ?? newSessionMenu.shellLaunch(
            fallbackDirectory: NSHomeDirectory())
        else { return }
        // The group's agent, the same one the ＋ menu's top-level rows run. This used to derive the
        // agent from the *account* instead — the implicit rule `Group.agent` replaces — so setting
        // a group to one agent and starting a session from the palette would quietly run another.
        let agent = launch.agent
        guard let command = agents?.adapters[agent]?.launchCommand(.prompt(action.prompt)) else { return }
        // `agent:` was missing here too, so a row started from the palette was *stored* as Claude
        // no matter whose command line it had just been given — the launcher then read the wrong
        // adapter back off it for resume and usage.
        launch = NewSessionMenu.Launch(
            kind: launch.kind,
            command: command,
            cwd: launch.cwd,
            accountKey: launch.accountKey,
            groupID: launch.groupID,
            agent: agent)
        newSessionMenu.perform(launch)
    }

    // MARK: - Launching

    /// Starts a session for a resolved `Launch` (see `SessionLauncher.start`). A failure is modal:
    /// the user just asked for this and nothing else on screen explains why it did not happen.
    public func launch(_ launch: NewSessionMenu.Launch) {
        switch launcher.start(launch) {
        case .success:
            // The Codex hooks offer wants a session that actually started, not just a resolved
            // launch — a directory that turned out missing must not put the sheet up for nothing.
            // `launch.accountKey` may be `nil` (the group has no default, so the user's own shell
            // decides); the primary account is the honest fallback there, exactly the way
            // `statuslineAccountKey` falls back for Claude.
            if launch.agent == .codex {
                offerCodexHooksIfNeeded(accountKey: launch.accountKey ?? Account.defaultKey(for: .codex))
            }
        case .failure(.missingDirectory(let path)):
            presentLaunchFailure("\(path) is not a directory.")
        case .failure(.spawnFailed(let reason)):
            presentLaunchFailure(reason)
        case .failure(.unknownSession):
            presentLaunchFailure("unknown session")
        }
    }

    /// The grid a terminal opens at — the *pane's*, not the window's.
    ///
    /// With one pane per row those were the same number, which is why this took no argument
    /// before. A split pane is a fraction of the window, and opening it at the window's grid means
    /// the shell writes its first prompt at the wrong width and the pane reflows on its first
    /// frame — visible on every ⌘D.
    ///
    /// Three sources, in order:
    ///
    /// 1. the pane's own view, once it exists and has been laid out — the reopen path, where
    ///    `applyPaneTree` has already run;
    /// 2. the tree, projected onto the container's bounds — the *split* path, which is the one
    ///    that matters. `AppStore` delivers change sets on the next turn of the run loop
    ///    (`signal.add`), so `SessionLauncher.addTerminal` mutates the tree and opens the shell
    ///    inside one turn: there is no laid-out view for the new pane yet, and waiting for one
    ///    would mean opening the shell a turn later than the split;
    /// 3. the first pane's view, then a plain default — the paths with no geometry at all.
    private func launchSize(for terminal: TerminalID) -> TerminalSize {
        if let view = panes[terminal]?.metalView, view.bounds.width > 1, view.bounds.height > 1 {
            return view.gridSizeForBounds()
        }
        if let projected = projectedLaunchSize(for: terminal) { return projected }
        return metalView?.gridSizeForBounds() ?? TerminalSize(rows: 40, cols: 120)
    }

    /// The grid a pane *will* have, from the tree alone: its share of the container, converted with
    /// the shared render context's cell metrics. `nil` when there is no geometry to project onto —
    /// no cell metrics (a test with no renderer) or a container with no bounds yet.
    func projectedLaunchSize(for terminal: TerminalID) -> TerminalSize? {
        guard let cell = launchCellMetrics?(), cell.width > 0, cell.height > 0,
            let session = store.state.session(owning: terminal),
            let tab = session.tab(containing: terminal)
        else { return nil }

        var area = detail.paneContainer.bounds
        // ⌘T on a single-tab row makes the strip appear, so the pane area is about to lose
        // `stripHeight` that the container's current bounds still include.
        if session.tabs.count > 1, detail.tabStrip.isHidden {
            area.size.height -= TabStripMetrics.stripHeight
        }
        guard area.width > 1, area.height > 1,
            var rect = tab.root.frames(in: area, divider: SplitMetrics.dividerThickness)[terminal]
        else { return nil }
        // Likewise the header: a tab that will show more than one pane puts 28 pt of chrome
        // above each of them, and the shell must not spawn those rows too tall.
        if tab.visibleTerminalIDs.count > 1 {
            rect.size.height = max(0, rect.height - PaneHeaderMetrics.height)
        }

        // Same arithmetic as `TerminalMetalView.gridSizeForBounds`, on a rectangle rather than a
        // view: points → device pixels → whole cells, leftovers cleared at the right/bottom edge.
        let scale = window.backingScaleFactor
        let cols = max(1, Int((rect.width * scale).rounded(.down)) / cell.width)
        let rows = max(1, Int((rect.height * scale).rounded(.down)) / cell.height)
        return TerminalSize(
            rows: UInt16(min(rows, Int(UInt16.max))),
            cols: UInt16(min(cols, Int(UInt16.max))),
            cellWidthPx: UInt16(min(cell.width, Int(UInt16.max))),
            cellHeightPx: UInt16(min(cell.height, Int(UInt16.max))))
    }

    // MARK: - Resume

    /// ⌘R: `claude --resume` the selected row (reopening its shell first if it has none).
    func resumeSelectedSession() {
        guard let id = store.state.selection else { return }
        resumeSession(id)
    }

    func resumeSession(_ id: SessionID) {
        let session = store.state.sessions[id]
        let name = session.flatMap { agents?.adapters[$0.agent]?.displayName } ?? "The agent"
        let outcome = launcher.resume(id)
        // A reopen of the *selected* row replaces its host session, which detaches the surface,
        // and the selection has not changed — so nothing else would re-attach it. Idempotent
        // when the row was another one: the selection change re-shows through the observer too.
        reattachSurface()
        switch outcome {
        case .success(.resumed):
            focusTerminalIfSessionShown()
        case .success(.agentRunning):
            showNotice("\(name) is already running in this session", for: .seconds(3))
        case .success(.nothingToResume):
            showNotice("No \(name) conversation to resume \u{00B7} the shell is back", for: .seconds(4))
        case .failure(let failure):
            showNotice(Self.reopenFailureNotice(failure))
        }
    }

    /// "Resume all in group" — the selected session's group, or `groupID`.
    func resumeAll(inGroup groupID: GroupID? = nil) {
        guard let group = groupID ?? store.state.selectedSession?.groupID else { return }
        let outcome = launcher.resumeAll(in: group)
        reattachSurface()
        let name = store.state.groups[group]?.name ?? "group"
        var text = "Resumed \(outcome.resumed.count) in \(name)"
        if !outcome.failed.isEmpty { text += " \u{00B7} \(outcome.failed.count) failed" }
        showNotice(text, for: .seconds(4))
    }

    /// The "auto-resume on launch" pass. `AppDelegate` calls it once the Claude integration is up,
    /// so every `claude --resume` runs through the shim and gets a `launch` frame. A row whose
    /// agent had already exited before the quit stays a plain shell — it can still be resumed by
    /// hand.
    public func autoResumeIfEnabled() {
        guard store.state.autoResumeOnLaunch else { return }
        let ids = store.state.orderedSessions.filter { $0.agentExited != true }.map(\.id)
        let outcome = launcher.resumeAll(ids)
        reattachSurface()
        logger.info("auto-resume: \(outcome.resumed.count) resumed, \(outcome.failed.count) failed")
        if !outcome.resumed.isEmpty || !outcome.failed.isEmpty {
            var text = "Auto-resumed \(outcome.resumed.count) session\(outcome.resumed.count == 1 ? "" : "s")"
            if !outcome.failed.isEmpty { text += " \u{00B7} \(outcome.failed.count) failed" }
            showNotice(text, for: .seconds(6))
        }
    }

    /// Re-shows the selection after something replaced host sessions underneath it (a reopen).
    /// `applySelection` reads the store's *current* selection, which a `select` inside the launcher
    /// has already set even though its change set is delivered next turn.
    private func reattachSurface() {
        applySelection(focusTerminal: false)
    }

    func toggleAutoResume() {
        store.update { $0.setAutoResumeOnLaunch(!$0.autoResumeOnLaunch) }
    }

    /// The global spend-tracking switch (design: enable/disable, all sessions). Turning it back on
    /// re-reads every session's transcript right away, rather than leaving every badge and the
    /// status bar blank until each session's next hook fires.
    func toggleSessionSpend() {
        setShowSessionSpend(!store.state.showSessionSpend)
    }

    /// The Settings switch's form of the same: an absolute value rather than a flip.
    func setShowSessionSpend(_ isOn: Bool) {
        store.update { $0.setShowSessionSpend(isOn) }
        if isOn { agents?.refreshAllUsage() }
    }

    /// The periodic base-branch fetch (2026-09-13). `GitIntegration` reads the flag back through
    /// `ChangeSet.chrome` and arms or disarms its timer.
    func toggleOriginCheck() {
        store.update { $0.setCheckOriginPeriodically(!$0.checkOriginPeriodically) }
    }

    /// The "agent finished" banner switch. `AttentionNotifier` reads it back through
    /// `ChangeSet.chrome`; off takes the finished banners back.
    func toggleDoneNotification() {
        store.update { $0.setNotifyOnDone(!$0.notifyOnDone) }
    }

    // MARK: - Settings

    /// ⌘, and the palette's "Settings…" row. Centred over this window the first time it opens.
    public func presentSettings() {
        settings.present(over: window.isVisible ? window.frame : nil)
    }

    /// The window shows two facts the store does not hold and runs three flows that end in an
    /// alert; all of them belong to this controller (the `agents` coordinator, the consent sheets
    /// and their test hooks), so the Settings window gets them as closures.
    private func wireSettings() {
        settings.actions = SettingsWindowController.Actions(
            setShowSessionSpend: { [weak self] isOn in self?.setShowSessionSpend(isOn) },
            offerStatusline: { [weak self] key in self?.offerStatusline(accountKey: key, automatic: false) },
            removeStatusline: { [weak self] key in self?.removeStatusline(accountKey: key) },
            removeShellIntegration: { [weak self] in self?.removeShellIntegration() },
            statuslineProducers: { [weak self] in
                guard let self, let agents = self.agents else { return [:] }
                var producers: [String: StatuslineProducer] = [:]
                for key in self.store.state.accounts.keys {
                    producers[key] = agents.statuslineProducer(accountKey: key)
                }
                return producers
            },
            shellIntegrationInstalled: { [weak self] in self?.agents?.installer?.isInstalled },
            shellIntegrationDirectory: { [weak self] in
                guard let directory = self?.agents?.installer?.directory else { return nil }
                return (directory.path as NSString).abbreviatingWithTildeInPath
            },
            offerCodexHooks: { [weak self] key in self?.configureCodexHooks(accountKey: key) },
            removeCodexHooks: { [weak self] key in self?.removeCodexHooks(accountKey: key) },
            hooksDetections: { [weak self] in
                guard let self, let agents = self.agents else { return [:] }
                var detections: [String: CodexHooksDetection] = [:]
                for key in self.store.state.accounts.keys {
                    if let detection = agents.codexHooksDetection(accountKey: key) {
                        detections[key] = detection
                    }
                }
                return detections
            },
            capabilitiesByAgent: { [weak self] in
                guard let agents = self?.agents else { return [:] }
                return agents.adapters.mapValues(\.capabilities)
            },
            hooksInstallRequiredAgents: { [weak self] in
                guard let agents = self?.agents else { return [] }
                // `.installed` is Codex's own strategy (write hooks once, with consent); Claude's
                // `.perInvocation` shim has nothing to install, so it must never earn a row here.
                var required: Set<AgentKind> = []
                for (kind, adapter) in agents.adapters {
                    if case .installed = adapter.hookInstall { required.insert(kind) }
                }
                return required
            },
            agentDisplayNames: { [weak self] in
                guard let agents = self?.agents else { return [:] }
                return agents.adapters.mapValues(\.displayName)
            },
            installedShims: { [weak self] in
                // `ShimInstaller.ensureInstalled()` writes every bundled shim unconditionally at
                // startup (see its own header), so the bundled resource names are exactly what is
                // on disk once the app has actually started — which is always true by the time a
                // human can have the Settings window open.
                guard let installer = self?.agents?.installer else { return [] }
                return installer.resources.shimScripts.keys.sorted()
            },
            installedAgents: { [weak self] in
                // The ＋ menu's own list and order, so the Settings popup and the context-menu
                // picker can never offer a different set or a different order.
                self?.installedAdapters().map(\.kind) ?? []
            },
            setGroupAgent: { [weak self] groupID, agent in
                // Through the controller's writer, never `store.update` directly: it also
                // re-scopes the ＋ menu, which holds a value copy of the group.
                self?.setGroupAgent(groupID, agent: agent)
            })
    }

    /// The sheet's parent while Settings is up: a sheet on the main window would open *behind*
    /// the Settings window and read as nothing having happened. The automatic startup offer
    /// (`offerStatuslineIfNeeded`) runs before Settings can be open, so it always lands on `window`.
    private var sheetParent: NSWindow {
        if settings.isShown, let settingsWindow = settings.windowForTesting { return settingsWindow }
        return window
    }

    // MARK: - Theme

    /// Flips to the current preset's light/dark counterpart. The store is the only writer; the
    /// pixels follow from `ChangeSet.theme` → ``setTheme(_:)``.
    func toggleTheme() {
        store.update { $0.toggleTheme() }
    }

    /// The one place a preset change becomes pixels, and the sole observer of `ChangeSet.theme`.
    ///
    /// Order is deliberate. The window's appearance goes first because every system control and
    /// `NSVisualEffectView` in the window resolves from `effectiveAppearance`, and changing it
    /// cascades a repaint down the whole tree — so the explicit-token passes below land last and
    /// win wherever both apply. The terminals go last, because their repaint is the expensive one.
    func setTheme(_ new: Theme) {
        guard new != theme else { return }
        theme = new

        applyWindowAppearance(new, to: window)
        chrome.setTheme(new)
        sidebar.setTheme(new)
        toolbarController.theme = new
        detail.setTheme(new)
        // `DetailViewController.setTheme` does not reach the tab strip: `TabStripView` has no
        // setter at all and takes a theme only through `configure(_:theme:)`, so without this the
        // strip keeps the old colours until the next tab change.
        applyTabStrip()
        // `PaneContainerView.apply(theme:)` walks only the panes that are on screen. `panes` keeps
        // chrome for background tabs and hidden zoom siblings too, and those must not come back
        // wearing the old theme.
        for pane in panes.values { pane.chrome.apply(theme: new) }
        applyPaneHeaders()
        newSessionMenu.theme = new
        palette.theme = new
        promptCard.theme = new
        activityFeed.theme = new
        changes.theme = new
        rebaseSheet.theme = new
        deleteWorktreeSheet.theme = new
        deleteMergedWorktreesSheet.theme = new
        settings.theme = new
        cheatSheet.setTheme(new)

        // The palette and the prompt card are separate `NSPanel`s and re-derive their own
        // `NSAppearance` inside `applyTheme`. The cheat sheet is *not* a panel — it is a subview of
        // this window's content view — so it inherits the appearance set above and must not
        // override it.
        (host as? TerminalViewHost)?.setTheme(new)
    }

    // MARK: - Close / remove

    /// Overrides the "remove a working session?" alert: gets the session, returns whether to go
    /// ahead. Only asked for a `working` or `waiting` row. Tests set it.
    public var confirmRemove: ((Session) -> Bool)?

    /// Overrides the "remove a group with sessions in it?" alert: gets the group and its members,
    /// returns whether to go ahead. Only asked for a group that still has rows. Tests set it.
    public var confirmRemoveGroup: ((Group, [Session]) -> Bool)?

    /// Vetoes the relaunch after an update: gets the relaunch plan, returns whether to
    /// go ahead. Unset, the app relaunches without asking. Tests set it. See
    /// `restartForUpdate(installed:)`.
    public var confirmRestartForUpdate: ((RelaunchPlan) -> Bool)?

    /// Overrides the relaunch itself. Tests set it; the default spawns the `open` waiter
    /// and terminates the app.
    public var performRelaunch: ((RelaunchPlan) throws -> Void)?

    /// What a close confirmation will ask, as data. Built by `closePlan`, answered by
    /// `confirmClose` (or by a real `NSAlert`), so the whole decision is testable without one.
    public enum CloseChoice: Equatable, Sendable {
        case cancel
        case close
        /// Close the row *and* remove its worktree and branch (TKZ-70). Only ever offered for a
        /// merged worktree row that `GitIntegration.canDeleteWorktree` already approves of.
        case closeAndDeleteWorktree
    }

    public struct CloseSessionPlan: Equatable, Sendable {
        public var sessionID: SessionID
        public var title: String
        public var message: String
        /// In the order they are added to the alert, so **the first is the default button**.
        public var buttons: [CloseChoice]
        public var worktreePath: String?
        public var branch: String?
    }

    /// Overrides the close confirmation: gets the plan, returns what the user chose. Tests set it
    /// — an `NSAlert` never returns in a test process.
    ///
    /// `confirmRemove` (above) is the older, two-outcome seam and still works for the busy-row
    /// case that every existing suite uses; this one wins when both are set.
    public var confirmClose: ((CloseSessionPlan) -> CloseChoice)?

    /// What closing `session` should ask, or **`nil` for "ask nothing and close"** — which is what
    /// an idle row has always done and must keep doing.
    ///
    /// Pure, so the five cases are a test rather than five dialogs to open by hand. The only new
    /// one is the merged worktree row: it now asks, with *Close and Delete Worktree* as the
    /// default, where before it closed silently. That is a deliberate interruption on the rows
    /// closed most often, taken because leaving the worktree behind is the thing this ticket
    /// exists to stop.
    ///
    /// A **working** row is offered no delete, for the same reason the menu item is disabled for
    /// one: the agent may be editing files under the worktree. A `waiting` row is blocked on the
    /// human, not writing, so it keeps the offer — the same rule the rebase sheet keys on
    /// (`status == .working` alone), not a second one.
    static func closePlan(
        for session: Session, agentName: String, isMergedWorktree: Bool,
        worktreePath: String?, branch: String?, home: String
    ) -> CloseSessionPlan? {
        let title = "Close \u{201C}\(session.displayTitle)\u{201D}?"
        let offersDelete = isMergedWorktree && session.status != .working
        let busy: Bool
        switch session.status {
        case .working, .waiting: busy = true
        case .idle: busy = false
        }
        guard busy || offersDelete else { return nil }

        // The busy sentences are byte-identical to the ones this dialog has always shown.
        var message = ""
        switch session.status {
        case .working:
            message = "\(agentName) is still working in this session. Closing ends the shell and removes the row; the conversation is kept by \(agentName)."
        case .waiting:
            message = "This session is waiting for you. Closing ends the shell and removes the row; the conversation is kept by \(agentName)."
        case .idle:
            message = ""
        }
        if offersDelete {
            let where_ = worktreePath.map { PaneHeaderAdapter.abbreviatingHome($0, home: home) }
            let branchClause = branch.map { " and its branch \($0)" } ?? ""
            let at = where_.map { " at \($0)" } ?? ""
            let sentence = "Its pull request is merged. Closing removes the row; deleting also removes the worktree\(at)\(branchClause)."
            message = message.isEmpty ? sentence : message + " " + sentence
        }

        return CloseSessionPlan(
            sessionID: session.id,
            title: title,
            message: message,
            buttons: offersDelete ? [.closeAndDeleteWorktree, .close, .cancel] : [.close, .cancel],
            worktreePath: worktreePath,
            branch: branch)
    }

    static func buttonTitle(for choice: CloseChoice, offersDelete: Bool) -> String {
        switch choice {
        case .cancel: "Cancel"
        case .close: offersDelete ? "Close Only" : "Close"
        case .closeAndDeleteWorktree: "Close and Delete Worktree"
        }
    }

    /// ⌘W, the row's `×`, the context menu: the session goes — row, shell and snapshot. There is
    /// no "closed but kept" state (decision 2026-09-08: a terminal cannot be exited). A session
    /// that is `working` or `waiting` is confirmed first — Claude is mid-answer, or mid-question;
    /// an idle one goes at once, unless it is a merged worktree row, which is offered the delete
    /// (TKZ-70). The conversation itself is Claude Code's to keep, and the worktree is only ever
    /// touched when the user picks *Close and Delete Worktree*.
    ///
    /// See `closePlan` for the five cases and for which of them say nothing at all.
    func removeSelectedSession() {
        guard let id = store.state.selection else { return }
        removeSession(id)
    }

    func removeSession(_ id: SessionID) {
        guard let session = store.state.sessions[id] else { return }
        let name = agents?.adapters[session.agent]?.displayName ?? "the agent"
        let info = self.git?.service.repoInfo(for: id)
        // `canDeleteWorktree` and not the PR state alone: the safety rules (under the agent's own
        // worktree marker, opened as a `WT` row, nothing else running on it) gate the offer too.
        let merged = SidebarRowAdapter.isMerged(session) && self.git?.canDeleteWorktree(id) == true

        guard let plan = Self.closePlan(
            for: session, agentName: name, isMergedWorktree: merged,
            worktreePath: info?.toplevel, branch: session.git?.branch, home: home)
        else {
            launcher.remove(id)
            return
        }

        let offersDelete = plan.buttons.contains(.closeAndDeleteWorktree)
        let choice: CloseChoice
        if let confirmClose {
            choice = confirmClose(plan)
        } else if let confirmRemove, !offersDelete {
            choice = confirmRemove(session) ? .close : .cancel
        } else {
            choice = runCloseConfirmation(plan)
        }

        switch choice {
        case .cancel:
            return
        case .close:
            launcher.remove(id)
        case .closeAndDeleteWorktree:
            // Captured before the row goes: `deleteWorktreeRequest` reads `RepoInfo` and the
            // summary, and `launcher.remove` drops both. See `performWorktreeDelete`.
            guard var request = self.git?.deleteWorktreeRequest(for: id) else {
                launcher.remove(id)
                return
            }
            // Merged, so a plain `-d` will succeed. `force` stays false: ⇧⌘W has no
            // acknowledgement checkbox, so a dirty worktree comes back as "has uncommitted
            // changes — not deleted" and the row still closes. Forcing lives in the sheet.
            request.branchDelete = request.branch == nil ? .keep : .safe
            request.force = false
            launcher.remove(id)
            self.git?.deleteWorktree(request)
        }
    }

    /// The real alert for a `CloseSessionPlan`. Buttons are added in `plan.buttons` order, which
    /// is what makes the first one the default (Return); AppKit gives Cancel Escape.
    private func runCloseConfirmation(_ plan: CloseSessionPlan) -> CloseChoice {
        let offersDelete = plan.buttons.contains(.closeAndDeleteWorktree)
        let alert = NSAlert()
        alert.messageText = plan.title
        alert.informativeText = plan.message
        for choice in plan.buttons {
            alert.addButton(withTitle: Self.buttonTitle(for: choice, offersDelete: offersDelete))
        }
        alert.alertStyle = .warning
        let response = alert.runModal()
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard index >= 0, index < plan.buttons.count else { return .cancel }
        return plan.buttons[index]
    }

    /// The group header's context menu: the group goes, and with it every session in it — row,
    /// shell and snapshot, exactly as ⌘W sends one row. An empty group goes at once; one that
    /// still holds rows is confirmed first, once for the whole group rather than once per member,
    /// because a collapsed header hides what is about to be closed. Sessions are never reassigned
    /// to another group: dragging a row out first is how you keep it. Worktrees are not touched.
    func removeGroup(_ id: GroupID) {
        guard let group = store.state.groups[id] else { return }
        let members = store.state.sessions(in: id)
        if !members.isEmpty {
            let confirmed = confirmRemoveGroup?(group, members) ?? runConfirmation(
                title: "Remove \u{201C}\(group.name)\u{201D} and its \(members.count) session\(members.count == 1 ? "" : "s")?",
                message: Self.removeGroupMessage(members),
                button: "Remove")
            guard confirmed else { return }
        }
        launcher.removeGroup(id)
    }

    /// The alert's body. The busy count is called out because those are the rows the user would
    /// have been asked about one at a time had they closed them with ⌘W.
    ///
    /// "the worktrees on disk are not touched" is **still true and must stay**: removing a group
    /// is not *Delete Merged Worktrees…*, which is a separate item on the same menu (TKZ-70).
    /// Do not "fix" this sentence when you find the delete elsewhere in this file.
    private static func removeGroupMessage(_ members: [Session]) -> String {
        let busy = members.filter { member in
            switch member.status {
            case .working, .waiting: return true
            case .idle: return false
            }
        }.count
        var text = "Removing the group ends their shells and removes their rows"
        if busy > 0 {
            text += " \u{2014} \(busy) \(busy == 1 ? "is" : "are") still working or waiting on you"
        }
        text += ". The conversations are kept by their agents, and the worktrees on disk are not"
        text += " touched."
        return text
    }

    private func runConfirmation(title: String, message: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Context menus

    /// Right-click on a session row: Resume / Rename / Remove, each enabled only when it can do
    /// something. The row is addressed by id, never by the selection.
    func sessionContextMenu(for id: SessionID) -> NSMenu? {
        guard let session = store.state.sessions[id] else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false

        // `?? true` rather than `== true`: with no coordinator wired yet (a test harness, a window
        // still assembling) there is no adapter to ask, and the honest default is to offer Resume
        // rather than hide it on the strength of an absence. Only a *known* adapter that lacks
        // `.resume` turns it off.
        let resume = contextItem("Resume", action: #selector(contextResume(_:)), id: id.rawValue)
        resume.isEnabled = session.conversationId != nil && session.live?.observation == nil
            && (agents?.adapters[session.agent]?.capabilities.contains(.resume) ?? true)
        resume.identifier = ContextItemID.resume
        menu.addItem(resume)

        let rename = contextItem("Rename\u{2026}", action: #selector(contextRename(_:)), id: id.rawValue)
        rename.identifier = ContextItemID.rename
        menu.addItem(rename)
        menu.addItem(.separator())

        let remove = contextItem("Remove", action: #selector(contextRemove(_:)), id: id.rawValue)
        remove.identifier = ContextItemID.remove
        menu.addItem(remove)

        // Only on a worktree row, so a normal row's menu is byte-identical to what it was, and
        // right after Remove because it is the same family of thing: this row goes away.
        //
        // The reason lives in the **tooltip**, which is a first for a menu item here — the only
        // precedent (`groupAgentMenuItem`) folds it into the title instead. The ticket says
        // "disabled with the reason, like the rebase button", and that button's reason is
        // literally `rebaseButton.toolTip = model.rebaseHint`. Worth knowing: a menu tooltip needs
        // a hover and a second's dwell, so it is genuinely missable; if that turns out to matter,
        // the cheap escalation is the title precedent, not both.
        if session.showsWorktreeBadge {
            let agentName = agents?.adapters[session.agent]?.displayName ?? "the agent"
            let deleteWorktree = contextItem(
                "Delete Worktree\u{2026}", action: #selector(contextDeleteWorktree(_:)),
                id: id.rawValue)
            deleteWorktree.identifier = ContextItemID.deleteWorktree
            // With no coordinator wired yet there is nothing to ask, and for a *destructive*
            // item the honest default is the opposite of `Resume`'s: refuse rather than offer.
            let reason =
                git.map { $0.deleteWorktreeReason(for: id, agentName: agentName) }
                ?? "Waiting for this row's git status"
            deleteWorktree.isEnabled = reason == nil
            deleteWorktree.toolTip = reason
            menu.addItem(deleteWorktree)
        }

        // Per-session opt-out of token usage/spend (design: enable/disable, per session), on top
        // of the app menu's global switch. Offered regardless of the global switch's state: a
        // session marked "hidden" here stays hidden if the global switch later turns back on.
        let spendHidden = session.spendTrackingDisabled == true
        let spendToggle = contextItem(
            spendHidden ? "Show Spend for This Session" : "Hide Spend for This Session",
            action: #selector(contextToggleSpendTracking(_:)), id: id.rawValue)
        spendToggle.identifier = ContextItemID.toggleSpendTracking
        menu.addItem(spendToggle)

        // Per-session mute: no banners for this row, the badge and tint stay.
        let muted = session.notificationsMuted == true
        let muteToggle = contextItem(
            muted ? "Unmute Notifications" : "Mute Notifications",
            action: #selector(contextToggleMute(_:)), id: id.rawValue)
        muteToggle.identifier = ContextItemID.toggleMute
        menu.addItem(muteToggle)

        // Only offered when there is actually something to kill. Nothing in the system reclaims a
        // stalled process's memory — jetsam will not kill it — so when a build or test under this
        // session runs away, killing it by hand is the only way out. The pty's own shell is spared,
        // so the row stays usable. See `SessionMemory`.
        if let sample = sessionMemorySample(for: id) {
            if sample.descendantCount > 0 {
                // Describes what would actually be killed: the descendants and their bytes, never
                // the shell that is spared.
                let size = MainWindowController.megabytes(sample.descendantBytes)
                let what = sample.largestName.isEmpty ? "processes" : sample.largestName
                let kill = contextItem(
                    "Kill Processes (\(what), \(size))",
                    action: #selector(contextKillProcessTree(_:)), id: id.rawValue)
                kill.identifier = ContextItemID.killProcessTree
                menu.addItem(kill)
            }
        }

        // The colour and the default account belong to the group, not the row — but the row is what
        // you are pointing at when you decide the whole group needs one, so both pickers are on
        // both menus.
        menu.addItem(.separator())
        menu.addItem(groupColorMenuItem(for: session.groupID))
        menu.addItem(groupAgentMenuItem(for: session.groupID))
        menu.addItem(groupDefaultAccountMenuItem(for: session.groupID))
        return menu
    }

    /// Right-click on a group header: New session… / Resume all in group / Set Repo… / Remove
    /// group, plus the colour and default-account pickers.
    func groupContextMenu(for id: GroupID) -> NSMenu? {
        guard let group = store.state.groups[id] else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let new = contextItem("New session in \(group.name)\u{2026}", action: #selector(contextNewSession(_:)), id: id.rawValue)
        new.identifier = ContextItemID.newSession
        menu.addItem(new)
        let resumeAll = contextItem("Resume all in \(group.name)", action: #selector(contextResumeAll(_:)), id: id.rawValue)
        resumeAll.isEnabled = store.state.sessions(in: id).contains {
            $0.conversationId != nil && $0.live?.observation == nil
        }
        resumeAll.identifier = ContextItemID.resumeAll
        menu.addItem(resumeAll)
        // A group made by name is a bucket: until a folder is attached — here, or by its first
        // "New session in …", which goes straight to the folder picker — its ＋ menu has no
        // enabled `claude` row.
        let repo = contextItem(
            group.repoRoot == nil ? "Set Repo\u{2026}" : "Change Repo\u{2026}",
            action: #selector(contextSetGroupRepo(_:)), id: id.rawValue)
        repo.identifier = ContextItemID.groupRepo
        menu.addItem(repo)

        // Acts on the group's *sessions*, like "Resume all in <group>", so it sits with them
        // rather than next to "Remove group".
        //
        // Enabled on the cheap store-only test "has any worktree row", deliberately not "has any
        // *merged* worktree row": whether a branch is fully merged is only known after the
        // sheet's survey, so gating on the PR alone would hide the item from a group whose
        // merges were all squash-merged without one. The sheet's own empty state says so honestly.
        let worktreeRows = store.state.sessions(in: id).filter(\.showsWorktreeBadge)
        let merged = contextItem(
            "Delete Merged Worktrees\u{2026}", action: #selector(contextDeleteMergedWorktrees(_:)),
            id: id.rawValue)
        merged.identifier = ContextItemID.deleteMergedWorktrees
        merged.isEnabled = !worktreeRows.isEmpty
        merged.toolTip = worktreeRows.isEmpty ? "No worktree sessions in \(group.name)" : nil
        menu.addItem(merged)

        menu.addItem(.separator())

        let remove = contextItem("Remove group", action: #selector(contextRemoveGroup(_:)), id: id.rawValue)
        remove.identifier = ContextItemID.removeGroup
        menu.addItem(remove)

        menu.addItem(.separator())
        menu.addItem(groupColorMenuItem(for: id))
        menu.addItem(groupAgentMenuItem(for: id))
        menu.addItem(groupDefaultAccountMenuItem(for: id))
        return menu
    }

    // MARK: Group colour

    /// "Group color ▸": one item per `GroupPalette.swatches`, then **None**.
    ///
    /// The swatch is drawn as a small filled circle rather than left to a colour name alone — the
    /// point of the picker is that you pick by eye. It is deliberately not a template image, which
    /// AppKit would recolour to the menu's text colour.
    ///
    /// The current colour carries a checkmark. Matching goes through `GroupPalette.swatch(matching:)`,
    /// which compares 8-bit channels, so the mark still lands after a round trip through
    /// `state.json`. A colour that is not in the palette (an older build, a hand-edited file) simply
    /// leaves every item unchecked; it is not overwritten until the user picks something.
    private func groupColorMenuItem(for id: GroupID) -> NSMenuItem {
        let parent = NSMenuItem(title: "Group color", action: nil, keyEquivalent: "")
        parent.identifier = ContextItemID.groupColor
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let current = store.state.groups[id]?.color
        let currentSwatch = GroupPalette.swatch(matching: current)

        for swatch in GroupPalette.swatches {
            let item = colorItem(swatch.name, groupID: id, color: swatch.rgb)
            item.identifier = ContextItemID.groupColorSwatch(swatch.slug)
            item.image = Self.swatchImage(swatch.rgb)
            item.state = swatch == currentSwatch ? .on : .off
            submenu.addItem(item)
        }

        submenu.addItem(.separator())
        let none = colorItem("None", groupID: id, color: nil)
        none.identifier = ContextItemID.groupColorNone
        none.state = current == nil ? .on : .off
        submenu.addItem(none)

        parent.submenu = submenu
        return parent
    }

    /// Which group, and which colour. `contextItem(_:action:id:)` carries a single `String`, and a
    /// colour item needs both, so it gets its own `representedObject`.
    private struct GroupColorChoice {
        let groupID: GroupID
        let color: RGB?
    }

    private func colorItem(_ title: String, groupID: GroupID, color: RGB?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(contextSetGroupColor(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = GroupColorChoice(groupID: groupID, color: color)
        return item
    }

    private static let swatchDiameter: CGFloat = 10

    private static func swatchImage(_ color: RGB) -> NSImage {
        let size = NSSize(width: swatchDiameter, height: swatchDiameter)
        let image = NSImage(size: size, flipped: false) { rect in
            color.nsColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    @objc private func contextSetGroupColor(_ sender: Any?) {
        guard let choice = (sender as? NSMenuItem)?.representedObject as? GroupColorChoice else { return }
        store.update { $0.setGroupColor(choice.groupID, color: choice.color) }
    }

    // MARK: Group default account

    /// The one place `Group.defaultAccountKey` is written — the ＋ menu's submenu and the two
    /// context menus all land here.
    ///
    /// The re-``configure`` afterwards is load-bearing: `NewSessionMenu.group` is a value copy that
    /// `menuNeedsUpdate` rebuilds from, and a `defaultAccountKey` edit sets only `change.groups`
    /// (not `structure`), which `apply(_:)` deliberately does not re-scope the menu on.
    private func setGroupDefaultAccount(_ id: GroupID, key: String?) {
        store.update { $0.setGroupDefaultAccount(id, accountKey: key) }
        newSessionMenu.configure(state: store.state, groupID: id)
    }

    /// "Default account ▸": which account new sessions in this group get. Built like
    /// ``groupColorMenuItem(for:)`` — one row per known account, the current one checked, then
    /// **None**, which clears the default and leaves `CLAUDE_CONFIG_DIR` unset.
    ///
    /// A default naming an account that is no longer in `state.accounts` (a deleted `~/.claude-…`)
    /// gets a disabled, checked row saying `not found`, rather than a list with nothing marked.
    private func groupDefaultAccountMenuItem(for id: GroupID) -> NSMenuItem {
        let parent = NSMenuItem(title: "Default account", action: nil, keyEquivalent: "")
        parent.identifier = ContextItemID.groupAccount
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let current = store.state.groups[id]?.defaultAccountKey
        let accounts = store.state.accounts

        for key in accounts.keys.sorted() {
            let item = accountItem(accounts[key]?.label ?? key, groupID: id, key: key)
            item.identifier = ContextItemID.groupAccountRow(key)
            item.state = key == current ? .on : .off
            item.toolTip = accounts[key]?.configDir
            submenu.addItem(item)
        }
        if accounts.isEmpty {
            let empty = NSMenuItem(title: "No accounts configured", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        }
        if let current, accounts[current] == nil {
            let missing = NSMenuItem(title: "\(current) \u{2014} not found", action: nil, keyEquivalent: "")
            missing.isEnabled = false
            missing.state = .on
            missing.identifier = ContextItemID.groupAccountMissing
            submenu.addItem(missing)
        }

        submenu.addItem(.separator())
        let none = accountItem("None", groupID: id, key: nil)
        none.identifier = ContextItemID.groupAccountNone
        none.state = current == nil ? .on : .off
        none.toolTip = "CLAUDE_CONFIG_DIR is left unset \u{2014} your shell decides"
        submenu.addItem(none)

        parent.submenu = submenu
        return parent
    }

    /// Which group, and which account key (`nil` = clear) — the account twin of
    /// ``GroupColorChoice``, for the same reason: `contextItem(_:action:id:)` carries one `String`.
    private struct GroupAccountChoice {
        let groupID: GroupID
        let key: String?
    }

    // MARK: Group agent

    /// "Agent ▸": which agent **every new session in this group** starts.
    ///
    /// Twin of ``groupDefaultAccountMenuItem(for:)``, on both context menus for the same reason the
    /// colour and account pickers are: the setting belongs to the group, but the row is what you
    /// are pointing at when you decide the whole group needs one.
    ///
    /// Only *installed* agents get a row — a picker offering something that cannot run is not a
    /// choice. A group pointing at an uninstalled agent keeps its own row, checked and disabled,
    /// exactly the way ``ContextItemID/groupAccountMissing`` does: the group really is still set to
    /// it, and only the user can decide where to point it instead.
    private func groupAgentMenuItem(for id: GroupID) -> NSMenuItem {
        let current = store.state.groups[id]?.agent
        let installed = installedAdapters()
        let resolved = current.flatMap { c in installed.first { $0.kind == c } }
        let name = resolved?.displayName
            ?? current.map { c in adapterDisplayName(c) + " \u{2014} not installed" }
            ?? installed.first(where: { $0.kind == .claude })?.displayName
            ?? installed.first?.displayName
            ?? "none"
        let parent = NSMenuItem(title: "Agent: \(name)", action: nil, keyEquivalent: "")
        parent.identifier = ContextItemID.groupAgent
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        for adapter in installed {
            let item = NSMenuItem(
                title: adapter.displayName, action: #selector(contextSetGroupAgent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = GroupAgentChoice(groupID: id, agent: adapter.kind)
            item.identifier = ContextItemID.groupAgentRow(adapter.kind)
            item.state = adapter.kind == current ? .on : .off
            item.toolTip = adapter.binaryName
            submenu.addItem(item)
        }
        if installed.isEmpty {
            let empty = NSMenuItem(title: "No agents installed", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        }
        if let current, resolved == nil {
            let missing = NSMenuItem(
                title: "\(adapterDisplayName(current)) \u{2014} not installed", action: nil, keyEquivalent: "")
            missing.isEnabled = false
            missing.state = .on
            missing.identifier = ContextItemID.groupAgentMissing
            submenu.addItem(missing)
        }
        parent.submenu = submenu
        return parent
    }

    /// The installed adapters in the same stable order the ＋ menu draws them, so the two pickers
    /// never disagree about what is available or in what order.
    private func installedAdapters() -> [any AgentAdapter] {
        newSessionMenu.adapters.filter(newSessionMenu.isAdapterInstalled)
    }

    /// What to call an agent we may have no adapter for — its own name when we have one, its raw
    /// value when we do not, which is the honest answer for a kind from a newer build.
    private func adapterDisplayName(_ agent: AgentKind) -> String {
        agents?.adapters[agent]?.displayName
            ?? newSessionMenu.adapters.first { $0.kind == agent }?.displayName
            ?? agent.rawValue
    }

    /// Which group, and which agent — the agent twin of ``GroupAccountChoice``.
    private struct GroupAgentChoice {
        let groupID: GroupID
        let agent: AgentKind
    }

    /// The single writer. Re-``configure``s the ＋ menu for the same load-bearing reason
    /// ``setGroupDefaultAccount(_:key:)`` does: `NewSessionMenu.group` is a value copy, and a
    /// change set carrying only `groups` does not re-scope it, so the next `menuNeedsUpdate` would
    /// rebuild from the stale group and show the old agent.
    func setGroupAgent(_ id: GroupID, agent: AgentKind?) {
        store.update { $0.setGroupAgent(id, agent: agent) }
        newSessionMenu.configure(state: store.state, groupID: id)
    }

    @objc private func contextSetGroupAgent(_ sender: Any?) {
        guard let choice = (sender as? NSMenuItem)?.representedObject as? GroupAgentChoice else { return }
        setGroupAgent(choice.groupID, agent: choice.agent)
    }

    private func accountItem(_ title: String, groupID: GroupID, key: String?) -> NSMenuItem {
        let item = NSMenuItem(
            title: title, action: #selector(contextSetGroupDefaultAccount(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = GroupAccountChoice(groupID: groupID, key: key)
        return item
    }

    @objc private func contextSetGroupDefaultAccount(_ sender: Any?) {
        guard let choice = (sender as? NSMenuItem)?.representedObject as? GroupAccountChoice else { return }
        setGroupDefaultAccount(choice.groupID, key: choice.key)
    }

    /// Identifiers for the context-menu rows, so tests can find them.
    public enum ContextItemID {
        public static let resume = NSUserInterfaceItemIdentifier("tkzmux.context.resume")
        public static let rename = NSUserInterfaceItemIdentifier("tkzmux.context.rename")
        public static let remove = NSUserInterfaceItemIdentifier("tkzmux.context.remove")
        public static let deleteWorktree = NSUserInterfaceItemIdentifier("tkzmux.context.deleteWorktree")
        public static let killProcessTree = NSUserInterfaceItemIdentifier("tkzmux.context.killProcessTree")
        public static let toggleSpendTracking = NSUserInterfaceItemIdentifier("tkzmux.context.toggleSpendTracking")
        public static let toggleMute = NSUserInterfaceItemIdentifier("tkzmux.context.toggleMute")
        public static let newSession = NSUserInterfaceItemIdentifier("tkzmux.context.newSession")
        public static let resumeAll = NSUserInterfaceItemIdentifier("tkzmux.context.resumeAll")
        public static let groupRepo = NSUserInterfaceItemIdentifier("tkzmux.context.groupRepo")
        public static let removeGroup = NSUserInterfaceItemIdentifier("tkzmux.context.removeGroup")
        public static let deleteMergedWorktrees = NSUserInterfaceItemIdentifier("tkzmux.context.deleteMergedWorktrees")
        /// The "Group color" parent item; its `submenu` holds the swatches.
        public static let groupColor = NSUserInterfaceItemIdentifier("tkzmux.context.groupColor")
        public static let groupColorNone = NSUserInterfaceItemIdentifier("tkzmux.context.groupColor.none")
        /// One swatch, addressed by `GroupSwatch.slug`.
        public static func groupColorSwatch(_ slug: String) -> NSUserInterfaceItemIdentifier {
            NSUserInterfaceItemIdentifier("tkzmux.context.groupColor.\(slug)")
        }
        /// The "Default account" parent item; its `submenu` holds one row per account.
        public static let groupAccount = NSUserInterfaceItemIdentifier("tkzmux.context.groupAccount")
        public static let groupAccountNone = NSUserInterfaceItemIdentifier("tkzmux.context.groupAccount.none")
        /// The group's default names an account `state.accounts` no longer has.
        public static let groupAccountMissing =
            NSUserInterfaceItemIdentifier("tkzmux.context.groupAccount.missing")
        /// One account row, addressed by `Account.key`.
        public static func groupAccountRow(_ key: String) -> NSUserInterfaceItemIdentifier {
            NSUserInterfaceItemIdentifier("tkzmux.context.groupAccount.row.\(key)")
        }
        /// The "Agent" parent item; its `submenu` holds one row per installed agent.
        public static let groupAgent = NSUserInterfaceItemIdentifier("tkzmux.context.groupAgent")
        /// The group names an agent with no installed adapter.
        public static let groupAgentMissing =
            NSUserInterfaceItemIdentifier("tkzmux.context.groupAgent.missing")
        /// One agent row, addressed by `AgentKind.rawValue`.
        public static func groupAgentRow(_ agent: AgentKind) -> NSUserInterfaceItemIdentifier {
            NSUserInterfaceItemIdentifier("tkzmux.context.groupAgent.row.\(agent.rawValue)")
        }
    }

    private func contextItem(_ title: String, action: Selector, id: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = id
        return item
    }

    private func sessionID(from sender: Any?) -> SessionID? {
        ((sender as? NSMenuItem)?.representedObject as? String).flatMap(SessionID.init)
    }

    private func groupID(from sender: Any?) -> GroupID? {
        ((sender as? NSMenuItem)?.representedObject as? String).flatMap(GroupID.init)
    }

    @objc private func contextResume(_ sender: Any?) {
        guard let id = sessionID(from: sender) else { return }
        resumeSession(id)
    }

    @objc private func contextRename(_ sender: Any?) {
        guard let id = sessionID(from: sender) else { return }
        renameSession(id)
    }

    @objc private func contextRemove(_ sender: Any?) {
        guard let id = sessionID(from: sender) else { return }
        removeSession(id)
    }

    @objc private func contextDeleteWorktree(_ sender: Any?) {
        guard let id = sessionID(from: sender) else { return }
        presentDeleteWorktreeSheet(for: id)
    }

    @objc private func contextDeleteMergedWorktrees(_ sender: Any?) {
        guard let id = groupID(from: sender) else { return }
        presentDeleteMergedWorktreesSheet(for: id)
    }

    @objc private func contextToggleSpendTracking(_ sender: Any?) {
        guard let id = sessionID(from: sender) else { return }
        let hidden = store.state.sessions[id]?.spendTrackingDisabled == true
        store.update { $0.setSpendTrackingDisabled(id, !hidden) }
        // Turning it back on for this one session: no need to re-scan every session, only this one.
        if hidden { agents?.refreshUsageNow(for: id) }
    }

    @objc private func contextToggleMute(_ sender: Any?) {
        guard let id = sessionID(from: sender) else { return }
        let muted = store.state.sessions[id]?.notificationsMuted == true
        store.update { $0.setNotificationsMuted(id, !muted) }
    }

    /// Overrides the kill confirmation: return true to proceed. Tests set it — an alert needs a
    /// key window and a run loop.
    public var killProcessTreeConfirm: ((SessionMemorySample) -> Bool)?

    @objc private func contextKillProcessTree(_ sender: Any?) {
        guard let id = sessionID(from: sender) else { return }
        killProcessTree(for: id)
    }

    /// The row's process-subtree footprint, combined across every pane it holds: a build
    /// or a runaway test can land in any one of them, not only the first.
    private func sessionMemorySample(for id: SessionID) -> SessionMemorySample? {
        guard let host = host as? TerminalViewHost else { return nil }
        let pids = (store.state.sessions[id]?.terminalIDs ?? []).compactMap { host.pid(of: $0) }
        guard !pids.isEmpty else { return nil }
        // Each pane's own shell is its own root, so N panes must collapse to a single virtual
        // root: summing `processCount` across panes would count every pane's shell as a
        // "descendant", making an all-idle split row (N shells, 0 real descendants) look killable.
        var combined = pids.map(SessionMemory.sample(rootPid:)).reduce(SessionMemorySample.empty) {
            accumulated, sample in
            var result = accumulated
            result.footprintBytes += sample.footprintBytes
            result.processCount += sample.descendantCount
            result.rootBytes += sample.rootBytes
            result.truncated = result.truncated || sample.truncated
            if sample.largestBytes > result.largestBytes {
                result.largestName = sample.largestName
                result.largestPid = sample.largestPid
                result.largestBytes = sample.largestBytes
            }
            return result
        }
        combined.processCount += 1
        return combined
    }

    /// SIGKILLs everything under every pane's pty child, sparing the shells themselves.
    ///
    /// Confirmed first: this destroys whatever the user was running (a build, a test run, a
    /// Claude Code session), and unlike *Remove* it is not undoable by resuming.
    public func killProcessTree(for id: SessionID) {
        guard let host = host as? TerminalViewHost else { return }
        guard let sample = sessionMemorySample(for: id) else { return }
        guard sample.descendantCount > 0 else { return }

        if let killProcessTreeConfirm {
            guard killProcessTreeConfirm(sample) else { return }
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Kill this session's processes?"
            let count = sample.descendantCount
            let largest = sample.largestName.isEmpty
                ? "" : ", the largest being \u{201c}\(sample.largestName)\u{201d}"
            alert.informativeText = """
                \(count) process\(count == 1 ? "" : "es") under this session \
                \(count == 1 ? "is" : "are") holding \
                \(MainWindowController.megabytes(sample.descendantBytes))\(largest). \
                They will be killed immediately and anything they were doing is lost. The \
                session's own shell stays open.
                """
            alert.addButton(withTitle: "Kill")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        let pids = (store.state.sessions[id]?.terminalIDs ?? []).compactMap { host.pid(of: $0) }
        let killed = pids.flatMap { SessionMemory.terminateTree(rootPid: $0) }
        logger.info("killed \(killed.count) process(es) under session \(id.rawValue, privacy: .public)")
        showNotice("Killed \(killed.count) process\(killed.count == 1 ? "" : "es")")
        focusTerminalIfSessionShown()
    }

    static func megabytes(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        return mb >= 1024
            ? String(format: "%.1f GB", mb / 1024)
            : String(format: "%.0f MB", mb)
    }

    @objc private func contextNewSession(_ sender: Any?) {
        guard let id = groupID(from: sender) else { return }
        presentNewSessionMenu(for: id)
    }

    @objc private func contextResumeAll(_ sender: Any?) {
        guard let id = groupID(from: sender) else { return }
        resumeAll(inGroup: id)
    }

    @objc private func contextRemoveGroup(_ sender: Any?) {
        guard let id = groupID(from: sender) else { return }
        removeGroup(id)
    }

    @objc private func contextSetGroupRepo(_ sender: Any?) {
        guard let id = groupID(from: sender) else { return }
        presentFolderPanel(prompt: "Set repo",
                           message: "Choose the repo this group's sessions start in.") {
            [weak self] url in
            guard let self else { return }
            // No "already rooted there" refusal: the twin path, "New session in X…", roots the
            // group the user clicked whatever else points at that folder, and the item right below
            // this one cannot mean the opposite.
            self.store.update { $0.setGroupRepoRoot(id, path: url.standardizedFileURL.path) }
        }
    }

    // MARK: - Periodic snapshots

    /// Ticks the status strip so the `resets` countdown stays true without any service reporting.
    private func startStatusTickTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + Self.statusTickInterval,
            repeating: Self.statusTickInterval,
            leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.sampleSessionMemory()
                self?.updateStatusBar()
            }
        }
        statusTickTimer = timer
        timer.resume()
    }

    /// Reads each session's process-subtree footprint and pushes it into the store.
    ///
    /// Rides the once-a-minute status tick rather than a timer of its own: a sample costs one
    /// `proc_pid_rusage` per process in each session's tree, which is cheap but not free, and the
    /// number only matters at GB resolution.
    ///
    /// Only *bucket* changes are written. A steady session would otherwise produce a new value
    /// every minute, and every write is a `ChangeSet.sessions` entry that reloads that row — the
    /// one thing the sidebar's design exists to avoid.
    /// Takes the pids on the main thread, the syscalls off it, and the store write back on it.
    ///
    /// The walk is `proc_listchildpids` per node — a scan of the system process table, into a
    /// 4 KiB-element buffer — plus one `proc_pid_rusage` per process, for every pane of every row.
    /// On the main thread that is a stall once a minute for a number that is only ever read at GB
    /// resolution.
    ///
    /// `completion` exists for the tests, which need to know when the hop has landed.
    func sampleSessionMemory(completion: @escaping @MainActor @Sendable () -> Void = {}) {
        guard let host = host as? TerminalViewHost else { return completion() }
        let pids = host.sessionPids()
        guard !pids.isEmpty else { return completion() }
        Self.memorySampleQueue.async {
            let samples = pids.map { (id: $0.id, sample: SessionMemory.sample(rootPid: $0.pid)) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.applySessionMemory(samples)
                    completion()
                }
            }
        }
    }

    /// Where `sampleSessionMemory` does its syscalls.
    private static let memorySampleQueue = DispatchQueue(
        label: "tkzmux.session-memory", qos: .utility)

    /// The main-thread half: attribute the samples to rows, bucket them, write the ones that moved.
    private func applySessionMemory(_ samples: [(id: TerminalID, sample: SessionMemorySample)]) {
        // A row can hold several panes now; its footprint is the sum across all of them.
        var totals: [SessionID: UInt64] = [:]
        for (terminal, sample) in samples {
            guard let id = store.state.session(owning: terminal)?.id else { continue }
            totals[id, default: 0] += sample.footprintBytes
        }
        var updates: [(SessionID, UInt64)] = []
        for (id, bytes) in totals {
            let previous = store.state.sessions[id]?.live?.subtreeFootprintBytes
            guard Self.memoryBucket(bytes) != Self.memoryBucket(previous) else { continue }
            updates.append((id, bytes))
        }
        guard !updates.isEmpty else { return }
        store.update { state in
            for (id, bytes) in updates {
                state.updateLive(id) { $0.subtreeFootprintBytes = bytes }
            }
        }
    }

    /// Quantises a footprint so small drifts do not redraw a row: 256 MB steps below the badge
    /// threshold, and every 0.1 GB above it, where the number is actually on screen.
    static func memoryBucket(_ bytes: UInt64?) -> Int? {
        guard let bytes else { return nil }
        if bytes < SidebarRowAdapter.memoryBadgeThreshold {
            return Int(bytes / (256 * 1024 * 1024))
        }
        return 1_000_000 + Int(bytes / (100 * 1024 * 1024))
    }

    /// Every `snapshotInterval`, write the `.ghsnap` of every session that changed. Sessions the
    /// idle compressor already saved are skipped inside `snapshotAll` (their activity token has
    /// not moved), so a quiet sidebar costs nothing here.
    private func startSnapshotTimer() {
        guard let viewHost = host as? TerminalViewHost else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.snapshotInterval, repeating: Self.snapshotInterval,
                       leeway: .seconds(10))
        timer.setEventHandler { [weak viewHost, logger] in
            MainActor.assumeIsolated {
                guard let viewHost else { return }
                // Off-main writes: the encode stays on this queue (it reads the terminal under its
                // lock), the file I/O does not. See `snapshotAllOffMain`.
                viewHost.snapshotAllOffMain { sweep in
                    logger.info("periodic snapshot: saved=\(sweep.saved.count) skipped=\(sweep.skipped.count) failed=\(sweep.failed.count) bytes=\(sweep.totalBytes)")
                }
            }
        }
        snapshotTimer = timer
        timer.resume()
    }

    /// Overrides the modal alert a failed launch shows. Tests set it — `NSAlert.runModal()` in a
    /// test process blocks the run forever.
    public var onLaunchFailure: ((String) -> Void)?

    private func presentLaunchFailure(_ message: String) {
        logger.error("launch failed: \(message, privacy: .public)")
        if let onLaunchFailure {
            onLaunchFailure(message)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Could not start a session"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: - Terminal events

    /// Drains `host.events`. Nothing else consumes the stream — and an `AsyncStream` with no
    /// consumer buffers forever — so this is also what keeps it from growing.
    private func startEventPump() {
        let stream = host.events
        eventPump = Task { [weak self] in
            for await (id, event) in stream {
                guard let self else { return }
                handle(event, for: id)
            }
        }
    }

    private func handle(_ event: TerminalEvent, for id: TerminalID) {
        switch event {
        case .exited:
            // The shell ended (`exit`, Ctrl-D, a hang-up): the *pane* goes with it, and the row
            // only when it was the row's last pane. There is no "exited" row (2026-09-08). The
            // worktree may have gone too, so the list is re-read before the row is removed —
            // `closeTerminal` does both, in that order.
            launcher.closeTerminal(id)
        case .pwd(let raw):
            // OSC 7 from the ZDOTDIR wrapper on every `cd`. The pane's directory is what a split
            // starts in; the *row's* also follows it, but only from the focused pane — otherwise a
            // `cd` in a background pane would rename the sidebar row (2026-09-08).
            if let path = PwdDecoder.decode(raw) {
                store.update { state in
                    state.setPaneCwd(id, path: path)
                    if let session = state.session(owning: id), session.focusedTerminalID == id {
                        state.setShellCwd(session.id, path: path)
                    }
                }
            }
        case .progress(.remove, _):
            // `.zlogin` brackets the boot command in OSC 9;4, and *remove* means it has returned
            // — Claude quit, or never started (`claude: command not found`). Either way the
            // launch this pane was waiting on is over. Other progress states stay unread.
            if let session = store.state.session(owning: id),
                session.live?.agentStartup?.terminal == id
            {
                store.update { $0.endAgentStartup(session.id) }
            }
            // The same marker is how a ▶ Run's dev server is known to have stopped:
            // Ctrl-C, a crash, or the server exiting by itself. ■ turns back into ▶.
            if store.state.session(owning: id)?.live?.runPane?.terminal == id {
                store.update { $0.runPaneReturned(id) }
            }
        case .bell:
            // BEL is emitted by far too many things — a shell completion ding, `vim`, `htop` — to
            // mean anything about an agent's state. Only the structured OSC 9 notification below
            // (TKZ-85) is treated as evidence; a bare bell stays inert.
            break
        case .notification(let title, let body):
            // OSC 9 desktop notification (TKZ-85): evidence only when it lands in the pane that is
            // actually running the agent. A notification from a plain shell pane, or from a split
            // the agent is not running in, is not evidence about the agent — it could be `npm`,
            // `make`, anything else sharing the row.
            if let session = store.state.session(owning: id), session.paneHostsAgent(id) {
                agents?.handleTerminalNotification(sessionID: session.id, terminal: id, title: title, body: body)
            }
        case .clipboardWrite(let text):
            // OSC 52: the only way a program on the far side of ssh (Claude Code under herdr/tmux)
            // can reach the Mac clipboard — locally it also has pbcopy, which is why a local copy
            // worked while a remote one silently did not. Any pane may write, as in iTerm2/Ghostty.
            // An empty payload is a "clear" request; ignored, as `MouseController.handle` does, so
            // a program cannot wipe the user's clipboard.
            guard !text.isEmpty else { break }
            pasteboardWriter.writeString(text)
        default:
            // `.title` deliberately does not land in the store: `Session.title` is the rename slot
            // and a shell-set title is not a rename.
            break
        }
    }

    // MARK: Menu handlers

    /// Everything the main menu can dispatch. Actions with no implementation yet are deliberately
    /// absent, and since the handler filter that is what keeps them off the screen entirely: `MainMenu.build`
    /// gives an action with no handler no item, the cheat sheet walks that menu, and the palette
    /// filters on ``MenuDispatcher/performableActions``. Adding a `setHandler` line here is the
    /// whole of restoring a command to all three surfaces.
    ///
    /// Still unimplemented: `.reloadConfig`. Its id and chord stay in `ShortcutsTable`.
    private func registerMenuHandlers() {
        dispatcher.setHandler(.newSession) { [weak self] in self?.presentNewSessionMenu() }
        // ⇧⌘N — the sidebar's dashed "＋ New group" button as a chord, so a group can be made
        // with the sidebar hidden.
        dispatcher.setHandler(.newGroup) { [weak self] in self?.presentNewGroupPanel() }
        // ⌘I — the activity feed. Registering this is what put Notifications back in the menu,
        // the palette and the cheat sheet.
        dispatcher.setHandler(.notifications) { [weak self] in self?.toggleActivityFeed() }
        // ⌘, — the Settings window. The preference toggles that used to be their own
        // menu items live on its pages now and have no `ShortcutAction` any more.
        dispatcher.setHandler(.settings) { [weak self] in self?.presentSettings() }
        // ⌘O is "In another repo…" reached from the File menu: the folder becomes a group and
        // claude starts in it. One flow, two ways in.
        dispatcher.setHandler(.openFolder) { [weak self] in self?.presentAnotherRepoPanel() }
        dispatcher.setHandler(.closeTerminal) { [weak self] in self?.closeFocusedTerminal() }
        dispatcher.setHandler(.closeSession) { [weak self] in self?.removeSelectedSession() }
        // Not while the Settings window is key: ⌘W closes *it* (its own `performKeyEquivalent`
        // runs first), and ⇧⌘W must not remove a row the user cannot see. Gated on that one
        // window rather than on `window.isKeyWindow`, which is also false while the palette or
        // the prompt card panel is up — and those do want the commands.
        for action in [ShortcutAction.closeTerminal, .closeSession] {
            dispatcher.setEnabled(action) { [weak self] in
                guard let self, let settingsWindow = self.settings.windowForTesting else { return true }
                return NSApp.keyWindow !== settingsWindow
            }
        }
        dispatcher.setHandler(.searchSessions) { [weak self] in self?.beginSearch() }
        dispatcher.setHandler(.commandPalette) { [weak self] in self?.presentPalette(mode: .all) }
        dispatcher.setHandler(.toggleSidebar) { [weak self] in self?.toggleSidebar() }
        dispatcher.setHandler(.jumpToNeedsYou) { [weak self] in
            _ = self?.sidebar.selectFirstSessionNeedingAttention()
        }
        dispatcher.setHandler(.renameSession) { [weak self] in self?.renameSelectedSession() }
        dispatcher.setHandler(.copyLastMessage) { [weak self] in self?.copyLastMessage() }
        dispatcher.setHandler(.showFirstPrompt) { [weak self] in self?.toggleFirstPromptCard() }
        dispatcher.setHandler(.showChanges) { [weak self] in self?.toggleChangesViewer() }
        dispatcher.setHandler(.rebaseOntoBase) { [weak self] in self?.toggleRebaseSheet() }
        // Present in the menu whatever the branch's state (the menu is the inventory of what the
        // app can do), enabled only while there is something to rebase onto.
        dispatcher.setEnabled(.rebaseOntoBase) { [weak self] in
            guard let self, let id = self.store.state.selection else { return false }
            return self.git?.canRebaseOntoBase(id)
                ?? (self.store.state.sessions[id]?.git.map { $0.isOffBase && ($0.behindBase ?? 0) > 0 } ?? false)
        }
        // M5.2
        dispatcher.setHandler(.resumeSession) { [weak self] in self?.resumeSelectedSession() }
        dispatcher.setHandler(.resumeAllInGroup) { [weak self] in self?.resumeAll() }
        dispatcher.setHandler(.toggleTheme) { [weak self] in self?.toggleTheme() }
        // Font size (⌘+ / ⌘- / ⌘0): the store is the only writer; `ChangeSet.terminalFont` → the host rebuilds.
        // Enabled only while there is room to move, so the menu greys out at the bounds.
        dispatcher.setHandler(.increaseFontSize) { [weak self] in
            self?.store.update { $0.stepTerminalFontSize(by: 1) }
        }
        dispatcher.setEnabled(.increaseFontSize) { [weak self] in
            guard let self else { return false }
            return self.store.state.terminalFontSize < TerminalFontSize.range.upperBound
        }
        dispatcher.setHandler(.decreaseFontSize) { [weak self] in
            self?.store.update { $0.stepTerminalFontSize(by: -1) }
        }
        dispatcher.setEnabled(.decreaseFontSize) { [weak self] in
            guard let self else { return false }
            return self.store.state.terminalFontSize > TerminalFontSize.range.lowerBound
        }
        dispatcher.setHandler(.resetFontSize) { [weak self] in
            self?.store.update { $0.resetTerminalFontSize() }
        }
        dispatcher.setEnabled(.resetFontSize) { [weak self] in
            guard let self else { return false }
            return self.store.state.terminalFontSize != TerminalFontSize.standard
        }
        // The toolbar's ▶/■ as a chord. Enabled whenever the toolbar shows the button.
        dispatcher.setHandler(.runDevServer) { [weak self] in self?.toggleDevServer() }
        dispatcher.setEnabled(.runDevServer) { [weak self] in
            guard let self, let id = self.store.state.selection else { return false }
            return self.store.state.sessions[id]?.live != nil
        }
        dispatcher.setHandler(.nextSession) { [weak self] in
            self?.store.update { $0.selectAdjacentSession(offset: 1) }
        }
        dispatcher.setHandler(.previousSession) { [weak self] in
            self?.store.update { $0.selectAdjacentSession(offset: -1) }
        }
        for n in 1...9 {
            dispatcher.setHandler(.selectSession(n)) { [weak self] in
                self?.sidebar.selectSession(atVisibleIndex: n)
            }
        }
        registerPaneHandlers()
        // Last, so it sees every handler above: the palette's command rows are the same set the
        // menu builds items for.
        palette.performableCommands = dispatcher.performableActions
    }

    /// Panes and tabs.
    ///
    /// A command that moves focus without changing the tree's shape calls `focusPane` after its
    /// `store.update`: the `layout` branch applies selection with `focusTerminal: false` so a click
    /// is not fought by a re-assertion. A command that changes the shape cannot — the panes it
    /// would focus are built by the delivery, a turn later — and `showSelectedTerminals` restores
    /// the keyboard after the rebuild instead.
    private func registerPaneHandlers() {
        dispatcher.setHandler(.newTerminal) { [weak self] in self?.addTerminal(splitting: nil) }
        dispatcher.setHandler(.splitVertically) { [weak self] in
            self?.addTerminal(splitting: .horizontal)
        }
        dispatcher.setHandler(.splitHorizontally) { [weak self] in
            self?.addTerminal(splitting: .vertical)
        }
        for (action, direction) in [
            (ShortcutAction.focusPaneLeft, PaneDirection.left),
            (.focusPaneRight, .right),
            (.focusPaneUp, .up),
            (.focusPaneDown, .down),
        ] {
            dispatcher.setHandler(action) { [weak self] in self?.moveFocus(direction) }
        }
        dispatcher.setHandler(.equalizeSplits) { [weak self] in
            guard let self, let id = store.state.selection else { return }
            store.update { $0.equalizeSplits(in: id) }
        }
        dispatcher.setHandler(.zoomPane) { [weak self] in
            guard let self, let id = store.state.selection else { return }
            store.update { $0.zoomPane(nil, in: id) }
            if let focused = store.state.sessions[id]?.focusedTerminalID { focusPane(focused) }
        }
        dispatcher.setHandler(.nextTab) { [weak self] in self?.selectAdjacentTab(1) }
        dispatcher.setHandler(.previousTab) { [weak self] in self?.selectAdjacentTab(-1) }
    }

    /// ⌘T / ⌘D / ⇧⌘D. `axis` nil means a new tab.
    func addTerminal(splitting axis: PaneAxis?) {
        guard let id = store.state.selection else { return }
        switch launcher.addTerminal(to: id, splitting: axis) {
        case .success:
            // Focus follows in `showSelectedTerminals`: the new pane has no view until the store
            // delivers, so there is nothing to hand the keyboard to yet.
            break
        case .failure(let failure):
            showNotice(Self.reopenFailureNotice(failure))
        }
    }

    /// ⌘⌥ arrows.
    private func moveFocus(_ direction: PaneDirection) {
        guard let id = store.state.selection else { return }
        var moved: TerminalID?
        store.updating { moved = $0.focusPaneInDirection(direction, in: id) }
        if let moved { focusPane(moved) }
    }

    /// ⇧⌘] / ⇧⌘[.
    private func selectAdjacentTab(_ offset: Int) {
        guard let id = store.state.selection else { return }
        // The other tab's panes do not exist yet; `showSelectedTerminals` focuses after the build.
        store.update { $0.selectAdjacentTab(in: id, offset: offset) }
    }

    /// ⌘W. Closes what is on screen: a read-only file tab if one is showing, otherwise the focused
    /// pane — and when that is the row's last terminal this *is* Close Session, confirmation and
    /// all, which is the 2026-09-08 behaviour for every row that has one pane — i.e. every row that
    /// existed before this ticket.
    func closeFocusedTerminal() {
        guard let id = store.state.selection, let session = store.state.sessions[id] else { return }
        // A file tab is what the reader is looking at; closing it must never reach the session
        // underneath, which still has every terminal it had before the file was opened.
        if fileTabs[id]?.closeActive() == true {
            applyTabStrip()
            return
        }
        guard session.terminalCount > 1 else {
            removeSelectedSession()
            return
        }
        closeTerminal(session.focusedTerminalID)
    }

    /// Closes one pane of a row that has more than one — ⌘W on the focused pane, or the `×` in
    /// any pane's header. No confirmation for a pane: it is a shell, not a conversation. The
    /// row's *last* terminal is `closeFocusedTerminal`'s business, which confirms.
    func closeTerminal(_ terminal: TerminalID) {
        guard let session = store.state.session(owning: terminal), session.terminalCount > 1
        else { return }
        launcher.closeTerminal(terminal)
        if let focused = store.state.sessions[session.id]?.focusedTerminalID { focusPane(focused) }
    }

    /// Builds the menu bar for the current bindings and installs it. Called by `AppDelegate` once
    /// the window exists, because the handlers capture it.
    public func installMainMenu(appName: String = "tkzmux") {
        MainMenu.install(buildMainMenu(appName: appName))
    }

    /// The menu for the bindings in force right now. `installMainMenu` installs it; the cheat sheet
    /// reads its rows straight off it, which is why an edited `AppState.shortcuts` reaches the
    /// sheet without a relaunch even though the installed menu bar is only built at launch.
    func buildMainMenu(appName: String = "tkzmux") -> NSMenu {
        let shortcuts = ShortcutsTable.resolved(state: store.state)
        return MainMenu.build(appName: appName, shortcuts: shortcuts, dispatcher: dispatcher)
    }

    // MARK: Diagnostics

    /// One line for `TKZMUX_DEV_AUTOQUIT_MS`, so the default window can be smoke-tested headlessly.
    public func diagnosticsLine() -> String {
        let frame = window.frame
        // The same quantity `state.json` records — see `sidebarWidthForRestore`.
        let sidebarWidth = sidebarWidthForRestore
        return String(
            format: "main window: frame=%.0fx%.0f sidebar=%@ (%.0f pt) sessions=%d selection=%@",
            frame.width, frame.height,
            store.state.sidebarVisible ? "visible" : "collapsed",
            sidebarWidth,
            store.state.sessions.count,
            store.state.selection?.rawValue ?? "none")
    }
}
