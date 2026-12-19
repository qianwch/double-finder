import AppKit

class PanelViewController: NSViewController {
    var panelState: PanelState
    var isActive: Bool = false {
        didSet {
            updateActiveState()
            fileTableView?.isActivePanel = isActive
        }
    }

    private var driveButton: NSButton!
    private var driveButtonWidth: NSLayoutConstraint!
    private var driveBar: AppearanceAwareView!
    private var driveStack: NSStackView!
    private var driveBarHeight: NSLayoutConstraint!
    private var pathBar: PathBar!
    private var favoritesButton: NSButton!
    private var filterField: NSSearchField!
    private var filterHeightConstraint: NSLayoutConstraint!
    private var tabBar: TabBarView!
    private var tabBarHeightConstraint: NSLayoutConstraint!
    private var tabs: [PanelState] = []
    private var activeTab = 0
    var fileTableView: FileListView!
    private var statusBar: NSTextField!
    /// Status-bar "view size" slider: drives icon size + list font size together.
    private var zoomSlider: NSSlider!

    let side: PanelSide
    private var headerView: AppearanceAwareView!

    weak var panelDelegate: PanelViewControllerDelegate?

    init(panelState: PanelState, side: PanelSide) {
        self.panelState = panelState
        self.side = side
        super.init(nibName: nil, bundle: nil)
        panelState.foldersFirst = AppSettings.foldersFirst(for: side)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView()
        setupUI()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        bindPanelState()
        updateActiveState()
        fileTableView.isActivePanel = isActive
        observeVolumeChanges()
        observeRemoteSessions()
        startDiskSpaceTimer()
    }

    /// Free space keeps changing while the panel sits in the same directory --
    /// a copy in the other panel, a download, another app writing -- and none of
    /// that triggers a reload here, so the status-bar figure is re-read on a slow
    /// timer as well. The probe itself runs off the main actor (PanelState).
    private var diskSpaceTimer: Timer?
    private static let diskSpaceInterval: TimeInterval = 5

    private func startDiskSpaceTimer() {
        diskSpaceTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: Self.diskSpaceInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.panelState.refreshDiskSpace() }
        }
        timer.tolerance = 1   // never worth waking the CPU for on its own
        diskSpaceTimer = timer
    }

    /// Rebuilds the drive bar whenever the global remote-session list changes
    /// (a connect or a disconnect in either panel). If the session this panel is
    /// sitting in was removed, falls back to local first. The store is @MainActor
    /// and posts synchronously, so this always runs on the main thread.
    private func observeRemoteSessions() {
        NotificationCenter.default.addObserver(self, selector: #selector(remoteSessionsChanged),
                                               name: RemoteSessionStore.didChange, object: nil)
        // Plugin drives appear/disappear with their plugin (enable/disable, rescan).
        NotificationCenter.default.addObserver(self, selector: #selector(pluginsChanged),
                                               name: PluginManager.didChange, object: nil)
    }

    @objc private func pluginsChanged() { rebuildDriveBar() }

    @objc private func remoteSessionsChanged() {
        panelState.leaveRemovedSessions(existingIDs: RemoteSessionStore.shared.ids)
        rebuildDriveBar()
    }

    /// Tokens for the NSWorkspace mount/unmount/rename observers (removed in deinit).
    private var volumeObservers: [NSObjectProtocol] = []

    /// Rebuilds the drive bar whenever a volume is mounted, unmounted or renamed,
    /// so ejected disks disappear (and inserted ones appear) without restarting.
    /// On unmount, also falls a panel back to Home if its current directory was on
    /// the ejected volume (otherwise it'd be stuck on a now-dead path).
    private func observeVolumeChanges() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self = self else { return }
                if note.name == NSWorkspace.didUnmountNotification {
                    self.recoverIfCurrentPathLost()
                }
                self.rebuildDriveBar()
            }
            volumeObservers.append(token)
        }
    }

    /// If this panel is on a local path that no longer exists (its volume was just
    /// ejected), navigate back to the user's home directory.
    private func recoverIfCurrentPathLost() {
        guard !panelState.isRemote else { return }
        if !FileManager.default.fileExists(atPath: panelState.currentPath) {
            panelState.navigateLocal(to: NSHomeDirectory())
        }
    }

    /// Status bar is the only thing a free-space update touches, so it has its own
    /// setter — the disk-space timer must not drag the whole panel through
    /// `updateDisplay()` every few seconds.
    private func updateStatusBar() {
        statusBar.stringValue = panelState.statusText
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        volumeObservers.forEach { nc.removeObserver($0) }
        NotificationCenter.default.removeObserver(self)
        diskSpaceTimer?.invalidate()
    }

    private func setupUI() {
        view.wantsLayer = true

        // Drive (volume) buttons bar — TC-style row of mounted volumes, above the
        // header. Scrolls horizontally if there are more volumes than fit.
        driveBar = AppearanceAwareView()
        driveBar.backgroundColor = .controlBackgroundColor
        driveBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(driveBar)
        let driveScroll = NSScrollView()
        driveScroll.hasHorizontalScroller = false
        driveScroll.drawsBackground = false
        driveScroll.translatesAutoresizingMaskIntoConstraints = false
        driveBar.addSubview(driveScroll)
        driveStack = NSStackView()
        driveStack.orientation = .horizontal
        driveStack.spacing = 3
        driveStack.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        driveStack.translatesAutoresizingMaskIntoConstraints = false
        driveScroll.documentView = driveStack

        // Header
        headerView = AppearanceAwareView()
        headerView.backgroundColor = .controlColor
        headerView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerView)

        // Drive dropdown — disk icon on the left of the path bar; pops the volume
        // list (same as the bar, in a menu).
        driveButton = NSButton()
        driveButton.image = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "Drives")
        driveButton.imagePosition = .imageOnly
        driveButton.isBordered = false
        driveButton.bezelStyle = .texturedRounded
        driveButton.toolTip = tr("Drives")
        driveButton.target = self
        driveButton.action = #selector(showDriveMenu)
        driveButton.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(driveButton)

        // Path bar
        pathBar = PathBar()
        pathBar.translatesAutoresizingMaskIntoConstraints = false
        pathBar.onNavigate = { [weak self] path in
            guard let self = self else { return }
            self.activatePanel()
            self.panelState.navigate(to: path)
        }
        // Clicking anywhere in the breadcrumb (incl. empty area) activates the panel.
        pathBar.onActivate = { [weak self] in self?.activatePanel() }
        headerView.addSubview(pathBar)

        // Favorites entry point in the top-right corner of the panel.
        favoritesButton = NSButton()
        favoritesButton.image = NSImage(systemSymbolName: "bookmark", accessibilityDescription: "Favorites")
        favoritesButton.imagePosition = .imageOnly
        favoritesButton.isBordered = false
        favoritesButton.bezelStyle = .texturedRounded
        favoritesButton.toolTip = tr("Favorites")
        favoritesButton.target = self
        favoritesButton.action = #selector(showFavoritesMenu)
        favoritesButton.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(favoritesButton)

        // Folder tab bar (shown only when more than one tab)
        tabBar = TabBarView()
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        tabBar.onSelect = { [weak self] i in self?.selectTab(i) }
        tabBar.onClose = { [weak self] i in self?.closeTab(at: i) }
        tabBar.onNewTab = { [weak self] in self?.newTab() }
        tabBar.onCloseOthers = { [weak self] i in self?.closeOtherTabs(keeping: i) }
        tabBar.onCloseRight = { [weak self] i in self?.closeTabsToRight(of: i) }
        tabBar.onToggleLock = { [weak self] i in self?.toggleTabLock(at: i) }
        tabBar.onToggleFolderLock = { [weak self] i in self?.toggleTabFolderLock(at: i) }
        view.addSubview(tabBar)

        // File list view (owner-drawn)
        fileTableView = FileListView()
        fileTableView.side = side
        fileTableView.viewMode = AppSettings.viewMode(for: side)
        fileTableView.translatesAutoresizingMaskIntoConstraints = false
        fileTableView.fileDelegate = self
        view.addSubview(fileTableView)

        // Right-click context menu (FileListBodyView populates clickedRow for us).
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        fileTableView.contextMenu = contextMenu

        // Quick-filter bar (hidden until activated with Cmd+F)
        filterField = NSSearchField()
        filterField.placeholderString = tr("Filter — type to narrow, Esc to clear")
        filterField.font = NSFont.systemFont(ofSize: 11)
        filterField.controlSize = .small
        filterField.delegate = self
        filterField.isHidden = true
        filterField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(filterField)

        // Status bar
        statusBar = NSTextField(labelWithString: "")
        statusBar.font = NSFont.systemFont(ofSize: 10)
        statusBar.textColor = .secondaryLabelColor
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusBar)

        // View-size slider (right end of the status bar).
        zoomSlider = PanelZoomSlider(value: Double(AppSettings.iconSize(for: side)),
                              minValue: Double(AppSettings.zoomIconMin), maxValue: Double(AppSettings.zoomIconMax),
                              target: self, action: #selector(zoomChanged(_:)))
        zoomSlider.numberOfTickMarks = 0
        zoomSlider.altIncrementValue = Double(AppSettings.zoomIconStep)
        zoomSlider.controlSize = .mini
        zoomSlider.isContinuous = true
        zoomSlider.toolTip = tr("View size")
        zoomSlider.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(zoomSlider)

        guard let driveScroll = driveStack.enclosingScrollView else { return }
        driveBarHeight = driveBar.heightAnchor.constraint(equalToConstant: 26)
        driveButtonWidth = driveButton.widthAnchor.constraint(equalToConstant: 22)
        NSLayoutConstraint.activate([
            driveBar.topAnchor.constraint(equalTo: view.topAnchor),
            driveBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            driveBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            driveBarHeight,
            driveScroll.topAnchor.constraint(equalTo: driveBar.topAnchor),
            driveScroll.bottomAnchor.constraint(equalTo: driveBar.bottomAnchor),
            driveScroll.leadingAnchor.constraint(equalTo: driveBar.leadingAnchor),
            driveScroll.trailingAnchor.constraint(equalTo: driveBar.trailingAnchor),
            driveStack.heightAnchor.constraint(equalTo: driveScroll.heightAnchor),

            headerView.topAnchor.constraint(equalTo: driveBar.bottomAnchor),
            headerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 28),

            driveButton.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 4),
            driveButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            driveButtonWidth,
            driveButton.heightAnchor.constraint(equalToConstant: 20),

            pathBar.topAnchor.constraint(equalTo: headerView.topAnchor, constant: 3),
            pathBar.bottomAnchor.constraint(equalTo: headerView.bottomAnchor, constant: -3),
            pathBar.leadingAnchor.constraint(equalTo: driveButton.trailingAnchor, constant: 4),
            pathBar.trailingAnchor.constraint(equalTo: favoritesButton.leadingAnchor, constant: -4),

            favoritesButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -6),
            favoritesButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            favoritesButton.widthAnchor.constraint(equalToConstant: 22),
            favoritesButton.heightAnchor.constraint(equalToConstant: 20),

            tabBar.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            tabBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            fileTableView.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            fileTableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            fileTableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            fileTableView.bottomAnchor.constraint(equalTo: filterField.topAnchor),

            filterField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2),
            filterField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -2),
            filterField.bottomAnchor.constraint(equalTo: statusBar.topAnchor, constant: -1),

            statusBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            statusBar.trailingAnchor.constraint(equalTo: zoomSlider.leadingAnchor, constant: -8),
            zoomSlider.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            zoomSlider.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            zoomSlider.widthAnchor.constraint(equalToConstant: 88),
            statusBar.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -2),
            statusBar.heightAnchor.constraint(equalToConstant: 16),
        ])

        filterHeightConstraint = filterField.heightAnchor.constraint(equalToConstant: 0)
        filterHeightConstraint.isActive = true
        tabBarHeightConstraint = tabBar.heightAnchor.constraint(equalToConstant: 0)
        tabBarHeightConstraint.isActive = true

        applyDriveConfig()
    }

    /// Re-applies the active language to this panel's always-visible chrome
    /// (button tooltips, filter placeholder, column headers) and refreshes the status bar text.
    func relocalize() {
        driveButton?.toolTip = tr("Drives")
        favoritesButton?.toolTip = tr("Favorites")
        filterField?.placeholderString = tr("Filter — type to narrow, Esc to clear")
        zoomSlider?.toolTip = tr("View size")
        fileTableView?.relocalize()
        updateDisplay()   // re-read PanelState.statusText in the new language
    }

    // MARK: - View-size slider

    @objc private func zoomChanged(_ s: NSSlider) {
        let icon = AppSettings.iconSize(forZoomSliderValue: s.doubleValue)
        s.doubleValue = Double(icon)
        guard icon != AppSettings.iconSize(for: side)
                || AppSettings.listFontSize(for: side) != AppSettings.fontSize(forIconSize: icon) else { return }
        AppSettings.setViewZoom(icon: icon, side: side)
        panelDelegate?.panelViewControllerDidChangeViewZoom(self)
    }

    /// Mirrors this panel's effective icon size (shared value when linked).
    func syncZoomSlider() {
        zoomSlider?.doubleValue = Double(AppSettings.iconSize(for: side))
    }

    /// Every tab in this physical panel uses the same folder-priority setting.
    func applyFoldersFirstSetting() {
        ensureTabsInitialized()
        let enabled = AppSettings.foldersFirst(for: side)
        for state in tabs { state.foldersFirst = enabled }
    }

    // MARK: - Folder tabs
    private func ensureTabsInitialized() {
        if tabs.isEmpty { tabs = [panelState]; activeTab = 0 }
    }

    func newTab() {
        ensureTabsInitialized()
        let state = PanelState(path: panelState.currentPath)
        tabs.insert(state, at: activeTab + 1)
        activeTab += 1
        switchToActiveTab(load: true)
    }

    func closeTab(at index: Int) {
        ensureTabsInitialized()
        guard tabs.count > 1, index >= 0, index < tabs.count else { return }
        guard !tabs[index].isLocked else { return }   // locked tabs are protected
        tabs.remove(at: index)
        if activeTab >= tabs.count { activeTab = tabs.count - 1 }
        else if index < activeTab { activeTab -= 1 }
        switchToActiveTab(load: false)
    }

    func closeCurrentTab() { closeTab(at: activeTab) }

    /// Close every tab except `index` and any locked tab (context menu).
    func closeOtherTabs(keeping index: Int) {
        ensureTabsInitialized()
        guard index >= 0, index < tabs.count else { return }
        let keep = tabs[index]
        for i in TabClosePlan.othersToClose(count: tabs.count, keep: index, locked: tabs.map(\.isLocked)) {
            tabs.remove(at: i)
        }
        activeTab = tabs.firstIndex(where: { $0 === keep }) ?? 0
        switchToActiveTab(load: false)
    }

    /// Close every unlocked tab to the right of `index` (context menu).
    func closeTabsToRight(of index: Int) {
        ensureTabsInitialized()
        guard index >= 0, index < tabs.count else { return }
        let current = tabs[activeTab]
        for i in TabClosePlan.rightToClose(count: tabs.count, from: index, locked: tabs.map(\.isLocked)) {
            tabs.remove(at: i)
        }
        // rightToClose only removes indices > index, so `index` and everything to
        // its left survive. If the active tab was one of the closed (right,
        // unlocked) tabs, fall back to the anchor at `index`.
        activeTab = tabs.firstIndex(where: { $0 === current }) ?? min(index, tabs.count - 1)
        switchToActiveTab(load: false)
    }

    /// Toggle plain lock (context menu "Lock Tab"): close protection only.
    /// Clicking it while folder-locked switches to plain (drops folder memory).
    /// Locking freezes the tab's title at the directory shown right now, so the
    /// tab keeps naming its locked location however far it later navigates.
    func toggleTabLock(at index: Int) {
        ensureTabsInitialized()
        guard index >= 0, index < tabs.count else { return }
        let state = tabs[index]
        let wasPlain = state.isLocked && state.lockedPath == nil
        state.isLocked = !wasPlain
        state.lockedPath = nil
        state.lockedTitle = wasPlain ? nil : Self.tabTitle(for: state)
        refreshTabBar()
        panelDelegate?.panelViewControllerTabsDidChange(self)
    }

    /// Toggle folder lock (context menu "Lock Tab and Folder"): close
    /// protection + re-activating the tab snaps back to the folder captured
    /// here. Clicking it while plain-locked switches modes.
    func toggleTabFolderLock(at index: Int) {
        ensureTabsInitialized()
        guard index >= 0, index < tabs.count else { return }
        let state = tabs[index]
        if state.lockedPath != nil {
            state.isLocked = false
            state.lockedPath = nil
            state.lockedTitle = nil
        } else if let folder = state.lockableFolder {
            state.isLocked = true
            state.lockedPath = folder
            state.lockedTitle = Self.tabTitle(for: state)
        } else {
            return   // no capturable folder (the menu item is disabled then)
        }
        refreshTabBar()
        panelDelegate?.panelViewControllerTabsDidChange(self)
    }

    func selectTab(_ index: Int) {
        ensureTabsInitialized()
        guard index >= 0, index < tabs.count, index != activeTab else { return }
        activeTab = index
        switchToActiveTab(load: false)
    }

    func nextTab() {
        ensureTabsInitialized()
        guard tabs.count > 1 else { return }
        activeTab = (activeTab + 1) % tabs.count
        switchToActiveTab(load: false)
    }

    func previousTab() {
        ensureTabsInitialized()
        guard tabs.count > 1 else { return }
        activeTab = (activeTab + tabs.count - 1) % tabs.count
        switchToActiveTab(load: false)
    }

    func exportTabs() -> ([PanelState], Int) { ensureTabsInitialized(); return (tabs, activeTab) }

    func importTabs(_ newTabs: [PanelState], active: Int) {
        tabs = newTabs.isEmpty ? [panelState] : newTabs
        activeTab = max(0, min(active, tabs.count - 1))
        // Panel swap (⌘U) and launch restore relocate whole tab sets — that's
        // not a user tab switch, so folder-locked tabs keep their current path.
        switchToActiveTab(load: false, snapLocked: false)
    }

    private func switchToActiveTab(load: Bool, snapLocked: Bool = true) {
        let state = tabs[activeTab]
        let reactivated = state !== panelState
        rebind(to: state)
        if snapLocked, reactivated, state.isLocked,
           let locked = state.lockedPath, locked != state.currentPath {
            // Folder-locked tab: switching back re-homes it to the folder
            // captured at lock time (navigating while it stays active is free).
            // navigateLocal also leaves any remote session the tab wandered into.
            state.navigateLocal(to: locked)
        } else if load || state.items.isEmpty {
            state.loadDirectory()
        }
        refreshTabBar()
        panelDelegate?.panelViewController(self, didActivateTab: state)
        panelDelegate?.panelViewControllerTabsDidChange(self)
    }

    /// The title a tab shows for `state`'s current location: the last path
    /// component ("/" at the root). Shared by `refreshTabBar` and the lock
    /// toggles, which freeze this value into `lockedTitle` at lock time.
    private static func tabTitle(for state: PanelState) -> String {
        let component = (state.currentPath as NSString).lastPathComponent
        return component.isEmpty ? "/" : component
    }

    private func refreshTabBar() {
        ensureTabsInitialized()
        let infos = tabs.map { s in
            TabBarView.TabInfo(
                title: s.lockedTitle ?? Self.tabTitle(for: s),
                lock: s.lockedPath != nil ? .folder : (s.isLocked ? .plain : .none),
                folderLockable: s.lockableFolder != nil)
        }
        tabBar.configure(tabs: infos, active: activeTab)
        tabBarHeightConstraint.constant = tabs.count > 1 ? 24 : 0
        tabBar.isHidden = tabs.count <= 1
    }

    // MARK: - Quick filter

    /// Type-to-search (TC quick search): a printable key in the file list opens the
    /// filter bar and appends the character, narrowing the list live. Continues the
    /// current filter if one is already active (Esc clears it).
    func beginQuickFilter(appending ch: Character) {
        beginFilter()                                  // reveal + focus the field
        let text = filterField.stringValue + String(ch)
        filterField.stringValue = text
        filterField.currentEditor()?.selectedRange = NSRange(location: text.count, length: 0)
        panelState.applyFilter(text)
    }

    func beginFilter() {
        filterField.isHidden = false
        filterHeightConstraint.constant = 24
        filterField.stringValue = panelState.filter
        view.window?.makeFirstResponder(filterField)
    }

    func endFilter(clearText: Bool) {
        if clearText && !panelState.filter.isEmpty {
            filterField.stringValue = ""
            panelState.applyFilter("")
        }
        filterField.isHidden = true
        filterHeightConstraint.constant = 0
        view.window?.makeFirstResponder(fileTableView.firstResponderTarget)
    }

    private var stateObservations: [Any] = []

    private func bindPanelState() {
        // Plain AppKit doesn't observe @Published, so PanelState calls this back
        // whenever its items change (notably after an async directory load).
        panelState.onChange = { [weak self] in
            self?.updateDisplay()
        }
        panelState.onNeedsPassword = { [weak self] archivePath in
            self?.handleArchivePassword(archivePath)
        }
        panelState.onError = { [weak self] error in self?.presentLoadError(error) }
        // A new free-space reading only affects the status bar.
        panelState.onDiskSpaceChange = { [weak self] in self?.updateStatusBar() }
        updateDisplay()
        panelState.refreshDiskSpace()
    }

    /// Surfaces a load error (e.g. a missing archive tool) as an alert, and backs
    /// the panel out of the archive it failed to open.
    private func presentLoadError(_ error: Error) {
        let wasInArchive = PanelState.archiveRoot(in: panelState.currentPath) != nil
        guard let window = view.window else { return }
        let alert = NSAlert()
        // Archive failures keep the archive-specific title; remote/other listing failures
        // (SFTP/S3 connection refused, auth, host down…) get a generic one.
        alert.messageText = wasInArchive ? tr("Can’t Open Archive") : tr("Can’t Open Folder")
        alert.informativeText = tr((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        alert.alertStyle = .warning
        alert.beginSheetModal(for: window) { [weak self] _ in
            if wasInArchive { self?.panelState.goUp() }   // leave the archive we couldn't read
        }
    }

    private func handleArchivePassword(_ archivePath: String) {
        panelDelegate?.panelViewController(self, requestPasswordFor: archivePath) { [weak self] pw in
            guard let self = self else { return }
            if let pw = pw, !pw.isEmpty {
                ArchivePasswords.set(archivePath, pw)
                self.panelState.loadDirectory()
            } else {
                self.panelState.goUp()   // cancelled — leave the archive
            }
        }
    }

    private var scrollMemory: [String: Int] = [:]   // path → top visible row
    private var lastDisplayedPath: String?
    private var lastDisplayedRemote: Bool = false
    private var lastDisplayedSessionID: String?

    /// Cached itemsVersion from the last time we fed items to the file list.
    /// Sentinel -1 ensures items are fed on the very first updateDisplay.
    private var lastFedItemsVersion: Int = -1
    /// Cached path from the last time we called pathBar.setPath.
    private var lastPathBarPath: String?

    /// Rebinds this view controller to a different PanelState (used when swapping
    /// the two panels). Re-wires the change callback and does a full refresh.
    func rebind(to newState: PanelState) {
        panelState = newState
        panelState.onChange = { [weak self] in self?.updateDisplay() }
        panelState.onNeedsPassword = { [weak self] archivePath in self?.handleArchivePassword(archivePath) }
        panelState.onError = { [weak self] error in self?.presentLoadError(error) }
        panelState.onDiskSpaceChange = { [weak self] in self?.updateStatusBar() }
        lastDisplayedPath = nil
        lastFedItemsVersion = -1
        lastPathBarPath = nil
        panelState.foldersFirst = AppSettings.foldersFirst(for: side)
        updateDisplay()
        panelState.refreshDiskSpace()
    }

    func updateDisplay() {
        let newPath = panelState.currentMemoryKey
        let pathChanged = newPath != lastDisplayedPath
        // Dismiss the quick-filter bar when the directory changes.
        if pathChanged && filterField != nil && !filterField.isHidden {
            filterField.isHidden = true
            filterHeightConstraint.constant = 0
        }
        let previousTopRow = fileTableView.topVisibleRow
        if pathChanged, let old = lastDisplayedPath {
            scrollMemory[old] = previousTopRow   // remember where we were
        }

        // Re-highlight the current volume on navigation, and also when toggling
        // between local and remote (connecting to S3/SFTP at the same path
        // string — e.g. "/" — wouldn't change `pathChanged`).
        let remoteChanged = panelState.isRemote != lastDisplayedRemote
        let sessionChanged = panelState.activeRemoteSessionID != lastDisplayedSessionID
        if pathChanged || remoteChanged || sessionChanged {
            lastDisplayedRemote = panelState.isRemote
            lastDisplayedSessionID = panelState.activeRemoteSessionID
            // Session labels are static, so switching drives only needs the cheap
            // highlight toggle — but a session change can swap which remote row is
            // active while `isRemote` stays true, so it must refresh highlights too.
            updateDriveSelection()
        }

        fileTableView.expandedPaths = panelState.expandedPaths
        // Drop-target resolution needs the panel's directory (".." row / empty space).
        // Deliberately the raw `currentPath`, not `PanelState.memoryKey(...)`:
        // memoryKey resolves symlinks and would no longer match `FileItem.path`.
        fileTableView.currentPath = panelState.currentPath
        // Only feed items to the file list when the underlying array actually
        // changed (itemsVersion bump). Cursor moves don't change items, so
        // skipping the reassignment avoids rebuilding the whole list each move.
        if panelState.itemsVersion != lastFedItemsVersion {
            fileTableView.items = panelState.items
            lastFedItemsVersion = panelState.itemsVersion
        }
        // selectedItems/cursorIndex are cheap and needed every call.
        fileTableView.allowsLocalFileURLs = !panelState.isRemote && panelState.remoteArchive == nil
            && PanelState.archiveRoot(in: panelState.currentPath) == nil
        fileTableView.selectedItems = panelState.selectedItems
        fileTableView.cursorIndex = panelState.cursorIndex
        // statusText is now O(1); always set it.
        updateStatusBar()
        // pathBar.setPath rebuilds the breadcrumb — skip when path hasn't changed.
        let currentPathRaw = panelState.currentPath
        if currentPathRaw != lastPathBarPath {
            pathBar.setPath(currentPathRaw)
            lastPathBarPath = currentPathRaw
        }
        panelDelegate?.panelViewControllerDidChangePath(self)
        fileTableView.updateSortIndicator(column: panelState.sortColumn.columnIdentifier,
                                           ascending: panelState.sortAscending)

        let scrollToCursor = panelState.pendingScrollToCursor
        panelState.pendingScrollToCursor = false

        if pathChanged {
            // Explicit file navigation wins over remembered scroll; ordinary
            // back/up navigation still keeps the directory's previous position.
            let topRow = scrollMemory[newPath] ?? 0
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panelState.currentMemoryKey == newPath else { return }
                if scrollToCursor {
                    self.fileTableView.ensureRowVisible(self.panelState.cursorIndex)
                } else {
                    self.fileTableView.scrollRowToTop(topRow)
                }
            }
            lastDisplayedPath = newPath
            if tabs.count > 1 { refreshTabBar() }   // keep tab titles in sync
        } else if scrollToCursor {
            // Keyboard / click cursor move: keep the cursor visible.
            fileTableView.ensureRowVisible(panelState.cursorIndex)
        } else {
            // Same-directory refresh: keep the current scroll position.
            DispatchQueue.main.async { [weak self] in self?.fileTableView.scrollRowToTop(previousTopRow) }
        }
    }

    private func updateActiveState() {
        guard headerView != nil else { return }
        if isActive {
            headerView.backgroundColor = NSColor.selectedContentBackgroundColor.withAlphaComponent(0.3)
        } else {
            headerView.backgroundColor = .controlColor
        }
    }

    // MARK: - Public methods called by MainViewController
    /// Moves the cursor by `delta` rows, optionally extending the selection
    /// (Shift+arrow). Routed through PanelState so it shares the click anchor.
    func moveCursor(by delta: Int, extending: Bool) {
        let target = panelState.cursorIndex + delta
        guard target >= 0, target < panelState.items.count else { return }
        panelState.moveCursor(to: target, extendingSelection: extending)
    }

    func toggleSelectionAtCursor() {
        let idx = panelState.cursorIndex
        // Space on a directory also kicks off a recursive size calculation.
        if idx >= 0, idx < panelState.items.count, panelState.items[idx].isDirectory {
            panelState.calculateSize(at: idx)
        }
        panelState.toggleSelection(at: idx)
        if idx + 1 < panelState.items.count {
            panelState.moveCursor(to: idx + 1, extendingSelection: false)
        }
    }

    func selectAll() {
        for item in panelState.items where item.name != ".." {
            panelState.selectedItems.insert(item.id)
        }
        updateDisplay()
    }

    func clearSelection() {
        panelState.clearSelection()
    }

    var currentItem: FileItem? {
        panelState.currentItem
    }

    var selectedOrCurrent: [FileItem] {
        if panelState.selectedItems.isEmpty {
            if let item = currentItem, item.name != ".." {
                return [item]
            }
            return []
        }
        return panelState.items.filter { panelState.selectedItems.contains($0.id) }
    }

    // MARK: - Favorites button
    @objc private func showFavoritesMenu() {
        panelDelegate?.panelViewControllerWantsActivation(self)
        // Drop the menu just below the button (button is non-flipped: y=0 is its bottom).
        makeFavoritesMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: -2), in: favoritesButton)
    }

    func makeFavoritesMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let add = NSMenuItem(title: tr("Add Current Folder"), action: #selector(favAddCurrent), keyEquivalent: "")
        add.target = self
        add.isEnabled = panelState.canFavoriteFolder
        menu.addItem(add)
        let organize = NSMenuItem(title: tr("Organize Favorites…"), action: #selector(favOrganize), keyEquivalent: "")
        organize.target = self
        menu.addItem(organize)

        if menu.appendFavoriteFolders(for: panelState, target: self, action: #selector(favGoTo(_:))) {
            menu.addItem(.separator())
            let remove = NSMenuItem(title: tr("Remove Current Folder"), action: #selector(favRemoveCurrent), keyEquivalent: "")
            remove.target = self
            menu.addItem(remove)
        }

        return menu
    }

    @objc private func favAddCurrent() { panelState.addFavorite() }
    @objc private func favRemoveCurrent() { panelState.removeCurrentFavorite() }
    @objc private func favOrganize() {
        NSApp.sendAction(#selector(MainViewController.organizeFavorites_menu), to: nil, from: self)
    }
    @objc private func favGoTo(_ sender: NSMenuItem) {
        guard let favorite = sender.representedObject as? FavoriteItem else { return }
        panelState.openFavorite(favorite)
    }

    // MARK: - Drive list (mounted volumes)

    /// Applies the drive-dropdown / drive-bar visibility settings and rebuilds.
    func applyDriveConfig() {
        driveButton.isHidden = !AppSettings.showDriveDropdown
        driveButtonWidth.constant = AppSettings.showDriveDropdown ? 22 : 0
        driveBar.isHidden = !AppSettings.showDriveBar
        driveBarHeight.constant = AppSettings.showDriveBar ? 26 : 0
        rebuildDriveBar()
    }

    /// Rebuilds the row of volume buttons, highlighting the current volume.
    private func rebuildDriveBar() {
        guard driveStack != nil else { return }
        driveStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard AppSettings.showDriveBar else { return }
        // On a remote connection (SFTP/S3) no local volume is "current".
        let current = panelState.isRemote ? nil : Volumes.mountPoint(of: panelState.currentPath)
        // Every open remote session (app-global) leads the bar as its own "drive",
        // the one this panel is in highlighted; ⏏ disconnects the session app-wide.
        let activeID = panelState.activeRemoteSessionID
        for session in RemoteSessionStore.shared.sessions {
            driveStack.addArrangedSubview(makeRemoteDriveRow(session: session,
                                                             active: session.id == activeID))
        }
        // File-system plugins not yet connected: one button each (TC's plugin
        // "drives"); clicking connects, after which the open session's row
        // above replaces it.
        let openIDs = RemoteSessionStore.shared.ids
        for reg in PluginManager.shared.fileSystems where !openIDs.contains(reg.driveID) {
            driveStack.addArrangedSubview(makePluginDriveButton(reg))
        }
        for vol in Volumes.mounted() {
            let b = NSButton(title: " " + vol.name, target: self, action: #selector(driveSelected(_:)))
            b.bezelStyle = .recessed
            b.setButtonType(.pushOnPushOff)
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.image = vol.icon
            b.imagePosition = .imageLeading
            b.identifier = NSUserInterfaceItemIdentifier(vol.url.path)
            b.toolTip = vol.menuTitle
            b.state = (vol.url.path == current) ? .on : .off
            if vol.isEjectable {
                // Right-click the drive button → Eject; plus an always-visible ⏏
                // button glued to its right that ejects on a direct click.
                b.menu = ejectContextMenu(for: vol)
                let eject = makeEjectButton(path: vol.url.path)
                let row = NSStackView(views: [b, eject])
                row.orientation = .horizontal
                row.spacing = 1
                driveStack.addArrangedSubview(row)
            } else {
                driveStack.addArrangedSubview(b)
            }
        }
    }

    private func makePluginDriveButton(_ reg: PluginManager.RegisteredFileSystem) -> NSView {
        let title = reg.extensionObject.displayName
        let b = NSButton(title: " " + title, target: self, action: #selector(pluginDriveSelected(_:)))
        b.bezelStyle = .recessed
        b.setButtonType(.pushOnPushOff)
        b.controlSize = .small
        b.font = .systemFont(ofSize: 11)
        b.image = NSImage(systemSymbolName: reg.extensionObject.symbolName, accessibilityDescription: title)
            ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: title)
        b.imagePosition = .imageLeading
        b.identifier = NSUserInterfaceItemIdentifier(reg.driveID)
        b.state = .off
        b.toolTip = tr("%@ (plugin)", reg.pluginName)
        return b
    }

    @objc private func pluginDriveSelected(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        sender.state = .off                     // the open session's row takes over the highlight
        activatePanel()
        panelDelegate?.panelViewController(self, openPluginDrive: id)
    }

    @objc private func pluginDriveMenuSelected(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        activatePanel()
        panelDelegate?.panelViewController(self, openPluginDrive: id)
    }

    /// Builds a drive-bar row for one open remote session: a nav button
    /// (highlighted when this panel is in the session) + a ⏏ that disconnects
    /// the session app-wide. The session id rides in the button identifiers /
    /// menu representedObject, same as volume rows carry their path.
    private func makeRemoteDriveRow(session: RemoteSession, active: Bool) -> NSView {
        let b = NSButton(title: " " + session.label, target: self,
                         action: #selector(remoteDriveSelected(_:)))
        b.bezelStyle = .recessed
        b.setButtonType(.pushOnPushOff)
        b.controlSize = .small
        b.font = .systemFont(ofSize: 11)
        b.image = NSImage(systemSymbolName: session.icon, accessibilityDescription: session.label)
        b.imagePosition = .imageLeading
        b.identifier = NSUserInterfaceItemIdentifier(session.id)
        b.state = active ? .on : .off
        b.toolTip = session.label
        // Right-click → Disconnect (reliable path alongside the inline ⏏).
        let menu = NSMenu()
        let mi = NSMenuItem(title: tr("Disconnect"), action: #selector(disconnectRemoteSession(_:)),
                            keyEquivalent: "")
        mi.target = self
        mi.image = Self.ejectImage
        mi.representedObject = session.id
        menu.addItem(mi)
        b.menu = menu
        let eject = NSButton(image: Self.ejectImage, target: self,
                             action: #selector(disconnectRemoteSession(_:)))
        eject.isBordered = false
        eject.imagePosition = .imageOnly
        eject.controlSize = .small
        eject.identifier = NSUserInterfaceItemIdentifier(session.id)
        eject.toolTip = tr("Disconnect")
        eject.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [b, eject])
        row.orientation = .horizontal
        row.spacing = 1
        return row
    }

    /// Small borderless ⏏ button that ejects the volume at `path` on click.
    private func makeEjectButton(path: String) -> NSButton {
        let eject = NSButton(image: Self.ejectImage, target: self, action: #selector(ejectDrive(_:)))
        eject.isBordered = false
        eject.imagePosition = .imageOnly
        eject.controlSize = .small
        eject.identifier = NSUserInterfaceItemIdentifier(path)
        eject.toolTip = tr("Eject")
        eject.setContentHuggingPriority(.required, for: .horizontal)
        return eject
    }

    /// Context menu shown on right-click of an ejectable drive button.
    private func ejectContextMenu(for vol: VolumeInfo) -> NSMenu {
        let menu = NSMenu()
        let item = NSMenuItem(title: tr("Eject"), action: #selector(ejectDrive(_:)), keyEquivalent: "")
        item.target = self
        item.image = Self.ejectImage
        item.representedObject = vol.url.path
        menu.addItem(item)
        return menu
    }

    /// ⏏ glyph for eject affordances (SF Symbol, sized for the drive bar).
    private static let ejectImage: NSImage = {
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        let img = NSImage(systemSymbolName: "eject", accessibilityDescription: "Eject")?
            .withSymbolConfiguration(cfg)
        return img ?? NSImage()
    }()

    /// Ejects the volume identified by the sender (drive-bar ⏏ button, right-click
    /// menu item, or dropdown menu item). The didUnmount observer rebuilds the bar.
    @objc private func ejectDrive(_ sender: Any?) {
        let path: String?
        if let menuItem = sender as? NSMenuItem {
            path = menuItem.representedObject as? String
        } else if let button = sender as? NSButton {
            path = button.identifier?.rawValue
        } else {
            path = nil
        }
        guard let path = path else { return }
        // Async: the unmount can take a moment (esp. network volumes) and must not
        // freeze the UI. The didUnmount observer rebuilds the bar on success.
        Volumes.eject(URL(fileURLWithPath: path)) { [weak self] error in
            guard let self = self, let error = error else { return }
            let alert = NSAlert()
            alert.messageText = tr("Could not eject the disk.")
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            if let window = self.view.window {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
    }

    /// Makes this the active panel (clicking any panel chrome should focus it).
    private func activatePanel() {
        panelDelegate?.panelViewControllerWantsActivation(self)
    }

    /// Alt+↓ (TC): drop the directory history down from the breadcrumb — newest
    /// first, the current entry checkmarked; picking one jumps to that index.
    func showHistoryMenu() {
        let ps = panelState
        guard ps.history.count > 1 else { NSSound.beep(); return }
        let menu = NSMenu()
        for (index, path) in ps.history.enumerated().reversed() {
            let item = NSMenuItem(title: (path as NSString).abbreviatingWithTildeInPath,
                                  action: #selector(historyMenuPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = index
            if index == ps.historyIndex { item.state = .on }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: pathBar.bounds.maxY), in: pathBar)
    }

    @objc private func historyMenuPicked(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int else { return }
        panelState.goToHistory(index: index)
    }

    @objc private func driveSelected(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        activatePanel()
        panelState.navigateLocal(to: driveDestination(volumePath: path))
    }

    /// TC-style drive-switch target: the panel's last directory on that volume →
    /// the other panel's directory when it's on the same volume → home (when the
    /// volume holds it) → the volume root.
    private func driveDestination(volumePath: String) -> String {
        DriveJump.destination(
            volumePath: volumePath,
            lastPath: panelState.volumeLastPath[volumePath],
            otherPanelPath: panelDelegate?.panelViewControllerOtherPanelLocalPath(self),
            homePath: NSHomeDirectory(),
            volumeOf: { Volumes.mountPoint(of: $0) },
            isDirectory: { path in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
                    && isDir.boolValue
            })
    }

    /// Clicking a remote drive: enter that session in this panel (restoring the
    /// panel's last browsed path there; re-click on the active one goes to root).
    @objc private func remoteDriveSelected(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let session = RemoteSessionStore.shared.session(withID: id) else { return }
        activatePanel()
        panelState.enterSession(session)
    }

    /// Dropdown variant of `remoteDriveSelected` (session id in representedObject).
    @objc private func remoteDriveMenuSelected(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let session = RemoteSessionStore.shared.session(withID: id) else { return }
        activatePanel()
        panelState.enterSession(session)
    }

    /// ⏏ / Disconnect on a remote drive: remove the session app-wide. The store's
    /// didChange observer then kicks ANY panel sitting in it back to local home
    /// and rebuilds both drive bars — one code path for both panels.
    @objc private func disconnectRemoteSession(_ sender: Any?) {
        let id = (sender as? NSMenuItem)?.representedObject as? String
            ?? (sender as? NSButton)?.identifier?.rawValue
        guard let id = id else { return }
        RemoteSessionStore.shared.remove(id: id)
    }

    /// Drive dropdown: pops the same volume list as a menu.
    @objc private func showDriveMenu() {
        let menu = NSMenu()
        // Open remote sessions lead the menu (mirroring the drive bar), each with
        // its own Disconnect item; the session this panel is in is checked.
        let sessions = RemoteSessionStore.shared.sessions
        let activeID = panelState.activeRemoteSessionID
        for session in sessions {
            let item = NSMenuItem(title: session.label, action: #selector(remoteDriveMenuSelected(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: session.icon, accessibilityDescription: session.label)
            item.representedObject = session.id
            item.state = session.id == activeID ? .on : .off
            menu.addItem(item)
            let disconnect = NSMenuItem(title: tr("Disconnect") + " " + session.label,
                                        action: #selector(disconnectRemoteSession(_:)), keyEquivalent: "")
            disconnect.target = self
            disconnect.image = Self.ejectImage
            disconnect.representedObject = session.id
            disconnect.indentationLevel = 1
            menu.addItem(disconnect)
        }
        let openIDs = RemoteSessionStore.shared.ids
        let pluginDrives = PluginManager.shared.fileSystems.filter { !openIDs.contains($0.driveID) }
        for reg in pluginDrives {
            let item = NSMenuItem(title: reg.extensionObject.displayName,
                                  action: #selector(pluginDriveMenuSelected(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: reg.extensionObject.symbolName,
                                 accessibilityDescription: reg.extensionObject.displayName)
            item.representedObject = reg.driveID
            menu.addItem(item)
        }
        if !sessions.isEmpty || !pluginDrives.isEmpty { menu.addItem(.separator()) }
        let current = panelState.isRemote ? nil : Volumes.mountPoint(of: panelState.currentPath)
        for vol in Volumes.mounted() {
            let item = NSMenuItem(title: vol.menuTitle, action: #selector(driveMenuSelected(_:)), keyEquivalent: "")
            item.target = self
            item.image = vol.icon
            item.representedObject = vol.url.path
            item.state = (vol.url.path == current) ? .on : .off
            menu.addItem(item)
            // Ejectable volumes get an inline ⏏ Eject item right beneath them.
            if vol.isEjectable {
                let eject = NSMenuItem(title: tr("Eject") + " " + vol.name,
                                       action: #selector(ejectDrive(_:)), keyEquivalent: "")
                eject.target = self
                eject.image = Self.ejectImage
                eject.representedObject = vol.url.path
                eject.indentationLevel = 1
                menu.addItem(eject)
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: driveButton.bounds.height + 2), in: driveButton)
    }

    @objc private func driveMenuSelected(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        activatePanel()
        panelState.navigateLocal(to: driveDestination(volumePath: path))
    }

    /// Updates only the highlighted drive (called on navigation / session switch).
    /// Volume rows carry their mount path as identifier, remote-session rows their
    /// session id — the namespaces can't collide (ids have a scheme prefix).
    private func updateDriveSelection() {
        guard driveStack != nil, AppSettings.showDriveBar else { return }
        let current = panelState.isRemote ? nil : Volumes.mountPoint(of: panelState.currentPath)
        let activeID = panelState.activeRemoteSessionID
        for sub in driveStack.arrangedSubviews {
            // Plain button, or the nav button is the first item of an ejectable row.
            let navButton = (sub as? NSButton) ?? (sub as? NSStackView)?.arrangedSubviews.first as? NSButton
            guard let key = navButton?.identifier?.rawValue else { navButton?.state = .off; continue }
            navButton?.state = (key == current || key == activeID) ? .on : .off
        }
    }
}

// MARK: - FileTableViewDelegate
extension PanelViewController: FileTableViewDelegate {
    func fileTableView(_ tableView: NSView, didDoubleClickItem item: FileItem) {
        panelDelegate?.panelViewController(self, didOpenItem: item)
    }

    func fileTableView(_ tableView: NSView, didPressEnterOnItem item: FileItem) {
        panelDelegate?.panelViewController(self, didOpenItem: item)
    }

    func fileTableViewDidChangeCursor(_ tableView: NSView, to index: Int) {
        panelState.cursorIndex = index
        panelState.selectionAnchor = index
        panelDelegate?.panelViewControllerWantsActivation(self)
    }

    func fileTableView(_ tableView: NSView, didClickRow row: Int, extend: Bool, toggle: Bool) {
        panelDelegate?.panelViewControllerWantsActivation(self)
        if extend {
            panelState.moveCursor(to: row, extendingSelection: true)
        } else if toggle {
            panelState.toggleSelection(at: row)
        } else {
            // Plain click: move cursor + anchor, keep any existing selection.
            panelState.moveCursor(to: row, extendingSelection: false)
        }
    }

    func fileTableViewWantsActivation(_ tableView: NSView) {
        panelDelegate?.panelViewControllerWantsActivation(self)
    }

    func fileTableView(_ tableView: NSView, didPressSpaceOnIndex index: Int) {
        toggleSelectionAtCursor()
    }

    func fileTableView(_ tableView: NSView, didClickColumn identifier: String) {
        guard let column = PanelState.SortColumn(columnIdentifier: identifier) else { return }
        panelState.applySort(column: column)
    }

    func fileTableView(_ tableView: NSView, didToggleExpand item: FileItem) {
        panelDelegate?.panelViewControllerWantsActivation(self)
        panelState.toggleExpand(item)
    }

    /// Above this size, an S3 file rename (= server-side copy of the whole object)
    /// is slow enough to deserve a cancelable progress sheet instead of blocking.
    static let largeS3RenameThreshold: Int64 = 256 << 20   // 256 MiB

    func fileTableView(_ tableView: NSView, didRename item: FileItem, to newName: String) {
        let state = panelState
        // Large S3 object: route to the progress-sheet rename (server-side copy can
        // take minutes). Small files / folders / other backends rename inline.
        if state.s3 != nil, !item.isDirectory, item.size > Self.largeS3RenameThreshold {
            panelDelegate?.panelViewController(self, renameLargeS3File: item, to: newName)
            return
        }
        Task {
            do {
                try await state.fs.rename(at: item.path, to: newName)
                // Update the renamed row in place — no network re-list, so the new
                // name shows immediately (an S3 re-list is slow and may not even
                // include the just-renamed object yet on eventually-consistent stores).
                await MainActor.run { state.applyLocalRename(oldPath: item.path, to: newName) }
            } catch {
                await MainActor.run {
                    if let window = self.view.window {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        alert.messageText = tr(msg)
                        alert.beginSheetModal(for: window)
                    }
                }
            }
        }
    }

    /// Begins an inline rename of the cursor row (F2 / menu).
    func beginInlineRename() {
        fileTableView.beginRename(row: panelState.cursorIndex)
    }

    func fileTableView(_ tableView: NSView, didDropFiles urls: [URL], move: Bool, destDir: String) {
        panelDelegate?.panelViewController(self, didDropFiles: urls, move: move, destDir: destDir)
    }

}

// MARK: - Quick filter field
extension PanelViewController: NSSearchFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === filterField else { return }
        panelState.applyFilter(filterField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === filterField else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            endFilter(clearText: true)
            return true
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.moveDown(_:)):
            endFilter(clearText: false)   // keep the filter, return to the list
            return true
        default:
            return false
        }
    }
}

// MARK: - NSMenuDelegate (context menu)
extension PanelViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        let row = fileTableView.clickedRow
        menu.removeAllItems()
        panelDelegate?.panelViewController(self, populateContextMenu: menu, forRow: row)
    }

    func menuDidClose(_ menu: NSMenu) {
        panelDelegate?.panelViewControllerDidCloseContextMenu(self)
    }
}

extension NSMenu {
    /// Both Favorites menus carry the full destination, including in submenus.
    /// Return whether the current folder is present so removal uses the same match.
    @MainActor
    func appendFavoriteFolders(for panel: PanelState?, target: AnyObject, action: Selector,
                               setImage: ((String, NSMenuItem) -> Void)? = nil) -> Bool {
        let (top, groups) = Favorites.grouped()
        guard !top.isEmpty || !groups.isEmpty else { return false }
        addItem(.separator())
        let current = panel?.currentFolderReference
        var includesCurrent = false
        func row(_ favorite: FavoriteItem) -> NSMenuItem {
            let item = NSMenuItem(title: favorite.menuTitle, action: action, keyEquivalent: "")
            item.target = target
            item.toolTip = favorite.displayPath
            item.representedObject = favorite
            setImage?("folder", item)
            if favorite.reference == current {
                item.state = .on
                includesCurrent = true
            }
            return item
        }
        for favorite in top { addItem(row(favorite)) }
        for (name, members) in groups {
            let group = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            setImage?("folder.fill", group)
            let submenu = NSMenu(title: name)
            for favorite in members { submenu.addItem(row(favorite)) }
            group.submenu = submenu
            addItem(group)
        }
        return includesCurrent
    }
}

/// Arrow keys use the same configured step as accessibility actions.
final class PanelZoomSlider: NSSlider {
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 123, 125: _ = accessibilityPerformDecrement()
        case 124, 126: _ = accessibilityPerformIncrement()
        default: super.keyDown(with: event)
        }
    }
}

// MARK: - PanelViewControllerDelegate
protocol PanelViewControllerDelegate: AnyObject {
    func panelViewController(_ vc: PanelViewController, didOpenItem item: FileItem)
    func panelViewControllerWantsActivation(_ vc: PanelViewController)
    func panelViewController(_ vc: PanelViewController, populateContextMenu menu: NSMenu, forRow row: Int)
    func panelViewControllerDidCloseContextMenu(_ vc: PanelViewController)
    func panelViewController(_ vc: PanelViewController, didActivateTab state: PanelState)
    func panelViewController(_ vc: PanelViewController, requestPasswordFor archivePath: String,
                             completion: @escaping (String?) -> Void)
    /// Called whenever the panel re-renders (directory change, refresh, etc.),
    /// so the command line prompt can follow the active panel's folder.
    func panelViewControllerDidChangePath(_ vc: PanelViewController)
    /// The tab set changed (new/close/select/lock) — persist it so tabs
    /// survive a crash, not just a clean quit.
    func panelViewControllerTabsDidChange(_ vc: PanelViewController)
    /// A status-bar view-size slider moved (icon + font size, shared by both panels).
    func panelViewControllerDidChangeViewZoom(_ vc: PanelViewController)
    /// Files were dropped onto this panel (from Finder / other apps / the other panel).
    func panelViewController(_ vc: PanelViewController, didDropFiles urls: [URL], move: Bool, destDir: String)
    /// Rename a large remote (S3) file via a cancelable progress sheet — a server-side
    /// copy of a multi-GB object can take minutes and must not silently block the UI.
    func panelViewController(_ vc: PanelViewController, renameLargeS3File item: FileItem, to newName: String)
    /// Drive bar / drive menu: open (connect + enter) a file-system plugin's drive.
    func panelViewController(_ vc: PanelViewController, openPluginDrive driveID: String)
    /// The *other* panel's current local directory, or nil when it is remote —
    /// used by the drive switch to land on the same directory when both panels
    /// share a volume. In-archive paths resolve to the folder holding the archive.
    func panelViewControllerOtherPanelLocalPath(_ vc: PanelViewController) -> String?
}

// MARK: - PathBar
class PathBar: NSView {
    var onNavigate: ((String) -> Void)?
    /// Fired on any mouse-down in the bar so the owning panel can become active.
    var onActivate: (() -> Void)?
    private var segmentStack: NSStackView!
    private var editField: NSTextField!
    private var isEditing = false
    private var currentPath = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        segmentStack = NSStackView()
        segmentStack.orientation = .horizontal
        segmentStack.spacing = 2
        segmentStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(segmentStack)

        editField = NCTextField()
        editField.font = NSFont.systemFont(ofSize: 12)
        editField.useSingleLineScrolling()
        editField.isHidden = true
        editField.translatesAutoresizingMaskIntoConstraints = false
        editField.delegate = self
        addSubview(editField)

        NSLayoutConstraint.activate([
            segmentStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            segmentStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            segmentStack.topAnchor.constraint(equalTo: topAnchor),
            segmentStack.bottomAnchor.constraint(equalTo: bottomAnchor),

            editField.leadingAnchor.constraint(equalTo: leadingAnchor),
            editField.trailingAnchor.constraint(equalTo: trailingAnchor),
            editField.topAnchor.constraint(equalTo: topAnchor),
            editField.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Double click on path to edit. Don't delay primary mouse events: the
        // recognizer otherwise holds single clicks for the double-click timeout
        // (~250ms+) before the segment button / activation fires, which makes
        // clicking the path bar feel laggy.
        let gesture = NSClickGestureRecognizer(target: self, action: #selector(segmentDoubleClicked))
        gesture.numberOfClicksRequired = 2
        gesture.delaysPrimaryMouseButtonEvents = false
        addGestureRecognizer(gesture)
    }

    func setPath(_ path: String) {
        let changed = path != currentPath
        currentPath = path
        if isEditing {
            // The directory changed under an in-progress edit (list navigation,
            // drive switch, …) — the typed path is stale, so drop the edit and
            // show the new location (TC behavior).
            guard changed else { return }
            editField.abortEditing()
            endEditing(navigate: false)
            return
        }
        rebuildSegments(path)
    }

    private func rebuildSegments(_ path: String) {
        segmentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        // Build path components
        var components: [(label: String, path: String)] = []
        var current = ""
        let parts = path.components(separatedBy: "/").filter { !$0.isEmpty }
        current = "/"
        components.append((label: "/", path: "/"))
        for part in parts {
            current = current == "/" ? "/\(part)" : "\(current)/\(part)"
            components.append((label: part, path: current))
        }

        for (i, comp) in components.enumerated() {
            let btn = NSButton(title: comp.label, target: self, action: #selector(segmentClicked(_:)))
            btn.bezelStyle = .inline
            btn.isBordered = false
            // The inline bezel draws its title in a muted gray by default; tint
            // the path near-black so the location reads at a glance, with the
            // current folder (last segment) emphasized Finder-style.
            btn.contentTintColor = .labelColor
            btn.font = NSFont.systemFont(ofSize: 11, weight: i == components.count - 1 ? .semibold : .regular)
            btn.tag = i
            btn.toolTip = comp.path
            btn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            segmentStack.addArrangedSubview(btn)

            if i < components.count - 1 {
                let sep = NSTextField(labelWithString: "›")
                sep.textColor = .tertiaryLabelColor
                sep.font = NSFont.systemFont(ofSize: 10)
                segmentStack.addArrangedSubview(sep)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        // Clicking the bar's empty area (segment buttons handle their own clicks
        // via onNavigate, which also activates) focuses the panel.
        onActivate?()
        super.mouseDown(with: event)
    }

    @objc private func segmentClicked(_ sender: NSButton) {
        guard let path = sender.toolTip else { return }
        onNavigate?(path)
    }

    @objc private func segmentDoubleClicked() {
        startEditing()
    }

    private func startEditing() {
        isEditing = true
        editField.stringValue = currentPath
        editField.isHidden = false
        segmentStack.isHidden = true
        editField.becomeFirstResponder()
        editField.selectText(nil)
    }

    private func endEditing(navigate: Bool) {
        isEditing = false
        editField.isHidden = true
        segmentStack.isHidden = false
        if navigate {
            let path = editField.stringValue
            onNavigate?(path)
        }
        rebuildSegments(currentPath)
    }
}

extension PathBar: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            endEditing(navigate: true)
            return true
        } else if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            endEditing(navigate: false)
            return true
        }
        return false
    }
}

class NCTextField: NSTextField {
    override func keyDown(with event: NSEvent) {
        // Let delegate handle enter/escape, pass other keys through
        if event.keyCode == 36 || event.keyCode == 53 { // Enter or Escape
            if let delegate = self.delegate {
                _ = delegate.control?(self, textView: currentEditor() as! NSTextView,
                                      doCommandBy: event.keyCode == 36 ?
                                      #selector(NSResponder.insertNewline(_:)) :
                                      #selector(NSResponder.cancelOperation(_:)))
            }
        } else {
            super.keyDown(with: event)
        }
    }
}
