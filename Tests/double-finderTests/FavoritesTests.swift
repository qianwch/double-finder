import AppKit
import XCTest
@testable import double_finder

/// FavoriteItem model + legacy migration + menu grouping. Uses the real
/// UserDefaults keys, so each test snapshots and restores them.
final class FavoritesTests: XCTestCase {
    private var savedItems: Any?
    private var savedLegacy: Any?

    override func setUp() {
        let d = UserDefaults.standard
        savedItems = d.object(forKey: "FavoriteItems")
        savedLegacy = d.object(forKey: "Favorites")
        d.removeObject(forKey: "FavoriteItems")
        d.removeObject(forKey: "Favorites")
    }

    override func tearDown() {
        let d = UserDefaults.standard
        if let v = savedItems { d.set(v, forKey: "FavoriteItems") } else { d.removeObject(forKey: "FavoriteItems") }
        if let v = savedLegacy { d.set(v, forKey: "Favorites") } else { d.removeObject(forKey: "Favorites") }
    }

    func testDisplayNameFallsBackToLeaf() {
        XCTAssertEqual(FavoriteItem(path: "/tmp/Projects").displayName, "Projects")
        XCTAssertEqual(FavoriteItem(path: "/tmp/Projects", name: "Work").displayName, "Work")
        XCTAssertEqual(FavoriteItem(path: "/").displayName, "/")
    }

    func testLegacyMigration() {
        UserDefaults.standard.set(["/a", "/b/c"], forKey: "Favorites")
        let items = Favorites.items()
        XCTAssertEqual(items.map(\.path), ["/a", "/b/c"])
        XCTAssertTrue(items.allSatisfy { $0.name.isEmpty && $0.group.isEmpty })
        // Legacy key consumed; new key written.
        XCTAssertNil(UserDefaults.standard.object(forKey: "Favorites"))
        XCTAssertNotNil(UserDefaults.standard.object(forKey: "FavoriteItems"))
        // Second read comes from the new store.
        XCTAssertEqual(Favorites.all(), ["/a", "/b/c"])
    }

    func testRoundTripPreservesNameAndGroup() {
        Favorites.setItems([FavoriteItem(path: "/x", name: "X!", group: "Dev"),
                            FavoriteItem(path: "/y")])
        let items = Favorites.items()
        XCTAssertEqual(items, [FavoriteItem(path: "/x", name: "X!", group: "Dev"),
                               FavoriteItem(path: "/y")])
    }

    func testAddRemoveContains() {
        Favorites.add("/one")
        Favorites.add("/one")            // no duplicate
        Favorites.add("/two")
        XCTAssertEqual(Favorites.all(), ["/one", "/two"])
        XCTAssertTrue(Favorites.contains("/one"))
        Favorites.remove("/one")
        XCTAssertEqual(Favorites.all(), ["/two"])
    }

    @MainActor
    func testAddingAndRemovingSFTPFolderDoesNotCollideWithLocalOrOtherServers() {
        _ = NSApplication.shared
        let controller = MainViewController()
        controller.appState = AppState()
        let panel = controller.appState.activePanelState
        panel.currentPath = "/tmp"
        controller.addCurrentFolderToFavorites()
        for connection in [
            SFTPConnection(host: "one.invalid", user: "alice"),
            SFTPConnection(host: "two.invalid", user: "alice"),
            SFTPConnection(host: "two.invalid", user: "bob"),
            SFTPConnection(host: "two.invalid", user: "bob", port: 2222),
            SFTPConnection(host: "two.invalid", user: "bob", port: 2222, remotePath: "/other", name: "Renamed")
        ] {
            panel.remote = .sftp(connection)
            controller.addCurrentFolderToFavorites()
        }
        XCTAssertEqual(Favorites.items().count, 5)
        controller.removeCurrentFolderFromFavorites()
        XCTAssertEqual(Favorites.items().count, 4)
        XCTAssertTrue(Favorites.contains("/tmp"))
    }

    @MainActor
    func testSFTPFolderSurvivesStorageGroupingAndMenuNavigation() throws {
        let app = NSApplication.shared
        let previous = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer { (app.mainMenu, app.windowsMenu, app.helpMenu) = previous }
        let controller = MainViewController()
        controller.appState = AppState()
        let source = controller.appState.activePanelState
        let connection = SFTPConnection(host: "dev.invalid", user: "alice", port: 2222,
                                        keyPath: "/keys/dev", remotePath: "/home", name: "My server")
        source.remote = .sftp(connection)
        source.currentPath = "/home/工作 #1"
        controller.addCurrentFolderToFavorites()
        var entry = try XCTUnwrap(Favorites.items().first)
        entry.name = "Project"
        entry.group = "Work"
        Favorites.setItems([entry])

        let delegate = AppDelegate()
        delegate.rebuildMenus()
        let menu = try XCTUnwrap(app.mainMenu?.item(withTitle: tr("Favorites"))?.submenu)
        delegate.menuNeedsUpdate(menu)
        let row = try XCTUnwrap(menu.item(withTitle: "Work")?.submenu?.items.first)
        XCTAssertTrue(row.title.contains("Project"))
        XCTAssertTrue(row.title.contains("alice@dev.invalid:2222"))
        XCTAssertEqual(row.toolTip, "sftp://alice@dev.invalid:2222/home/工作 #1")

        let target = FavoritePanel(path: "/tmp")
        let panel = PanelViewController(panelState: target, side: .right)
        let group = try XCTUnwrap(panel.makeFavoritesMenu().item(withTitle: "Work")?.submenu)
        XCTAssertEqual(group.items.first?.title, row.title)
        defer { RemoteSessionStore.shared.remove(id: RemoteSession.sftp(connection).id) }
        group.performActionForItem(at: 0)
        XCTAssertEqual(target.sftp, connection)
        XCTAssertEqual(target.currentPath, "/home/工作 #1")
        XCTAssertTrue(target.fs is SFTPFS)

        controller.appState.leftPanel = target
        controller.appState.activePanel = .left
        target.navigate(to: "/other")
        controller.openFavorite(try XCTUnwrap(row.representedObject as? FavoriteItem))
        XCTAssertEqual(target.history, ["/home/工作 #1", "/other", "/home/工作 #1"])
        XCTAssertEqual(target.sftp, connection)
    }

    @MainActor
    func testPanelMenuUsesLiveConnectionAndDistinguishesLocalFolderAtSamePath() throws {
        _ = NSApplication.shared
        let saved = SFTPConnection(host: "mirror.invalid", user: "alice", keyPath: "/keys/old")
        var live = saved
        live.keyPath = "/keys/new"
        RemoteSessionStore.shared.register(.sftp(live))
        defer { RemoteSessionStore.shared.remove(id: RemoteSession.sftp(live).id) }
        let state = FavoritePanel(path: "/usr")
        state.remote = .sftp(saved)
        state.addFavorite(at: "/usr/bin") // the folder selected in the context menu
        Favorites.add("/usr/bin")
        state.remote = .sftp(SFTPConnection(host: "other.invalid", user: "alice"))
        let panel = PanelViewController(panelState: state, side: .left)
        let menu = panel.makeFavoritesMenu()
        let remote = try XCTUnwrap(menu.items.firstIndex { $0.title.contains("mirror.invalid") })
        menu.performActionForItem(at: remote)
        XCTAssertEqual(state.sftp, live)
        XCTAssertEqual(state.currentPath, "/usr/bin")
        let updated = panel.makeFavoritesMenu()
        XCTAssertEqual(updated.items.filter { $0.state == .on }.map(\.title), [menu.items[remote].title])
        updated.performActionForItem(at: try XCTUnwrap(updated.items.firstIndex { $0.title == "bin" }))
        XCTAssertFalse(state.isRemote)
        XCTAssertEqual(state.currentPath, "/usr/bin")
        XCTAssertEqual(panel.makeFavoritesMenu().items.filter { $0.state == .on }.map(\.title), ["bin"])
    }

    @MainActor
    func testArchiveInsideSFTPCannotBecomeALocalFavorite() {
        let panel = FavoritePanel(path: "/tmp")
        let connection = SFTPConnection(host: "dev.invalid", user: "alice")
        panel.enterRemoteArchive(conn: connection, archivePath: "/tmp/a.zip", remoteDir: "/tmp")
        panel.addFavorite()
        panel.enterDownloadedArchive(localArchive: "/tmp/temp.7z", from: .sftp(connection), remoteDir: "/tmp")
        panel.navigate(to: "/tmp/temp.7z/docs")
        panel.addFavorite()
        XCTAssertTrue(Favorites.items().isEmpty)
    }

    /// Read-only: use the project's SFTP fixture and list a Linux directory.
    @MainActor
    func testLivePanelMenuReopensSFTPAfterDisconnect() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SFTP_LIVE"] == "1")
        _ = NSApplication.shared
        let connection = SFTPConnection(host: "10.17.20.55", user: "ubuntu")
        let id = RemoteSession.sftp(connection).id
        let previous = RemoteSessionStore.shared.session(withID: id)
        defer {
            RemoteSessionStore.shared.remove(id: id)
            if let previous { RemoteSessionStore.shared.register(previous) }
        }
        let source = PanelState(path: "/")
        let connected = expectation(description: "initial remote directory listed")
        source.onChange = { connected.fulfill() }
        source.onError = { XCTFail($0.localizedDescription) }
        source.connectSFTP(connection, initialPath: "/etc")
        await fulfillment(of: [connected], timeout: 30)
        source.onChange = nil
        XCTAssertEqual(source.sftp, connection)
        let sourcePanel = PanelViewController(panelState: source, side: .left)
        let menu = sourcePanel.makeFavoritesMenu()
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == tr("Add Current Folder") }))
        source.remote = nil
        RemoteSessionStore.shared.remove(id: id)

        let target = PanelState(path: "/")
        let targetPanel = PanelViewController(panelState: target, side: .right)
        let reopened = targetPanel.makeFavoritesMenu()
        let loaded = expectation(description: "remote /etc listed")
        target.onChange = { loaded.fulfill() }
        target.onError = { XCTFail($0.localizedDescription) }
        reopened.performActionForItem(at: try XCTUnwrap(reopened.items.firstIndex { $0.title.contains(connection.host) }))
        await fulfillment(of: [loaded], timeout: 30)
        target.onChange = nil
        XCTAssertEqual(target.sftp, connection)
        XCTAssertEqual(target.currentPath, "/etc")
        XCTAssertTrue(target.items.contains { $0.path == "/etc/apt" && $0.isDirectory })
        XCTAssertTrue(target.items.contains { $0.path == "/etc/os-release" && !$0.isDirectory })
    }

    func testGroupedOrdering() {
        Favorites.setItems([
            FavoriteItem(path: "/top1"),
            FavoriteItem(path: "/dev1", group: "Dev"),
            FavoriteItem(path: "/top2"),
            FavoriteItem(path: "/doc1", group: "Docs"),
            FavoriteItem(path: "/dev2", group: "Dev"),
        ])
        let (top, groups) = Favorites.grouped()
        XCTAssertEqual(top.map(\.path), ["/top1", "/top2"])
        XCTAssertEqual(groups.map(\.name), ["Dev", "Docs"])   // first-appearance order
        XCTAssertEqual(groups[0].items.map(\.path), ["/dev1", "/dev2"])
        XCTAssertEqual(groups[1].items.map(\.path), ["/doc1"])
    }
}

/// Keep real navigation and filesystem selection, without sending SSH requests.
@MainActor
private final class FavoritePanel: PanelState {
    override func loadDirectory(preserveSelection: Bool = false) {}
}
