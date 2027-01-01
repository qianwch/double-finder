import AppKit
import XCTest
@testable import double_finder

@MainActor
final class PanelSelectionTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        for name in ["a", "b", "c", "d", "e", ".hidden"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func waitForLoad(_ panel: PanelState) async throws {
        for _ in 0..<400 where panel.isLoading { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(panel.isLoading)
    }

    private func row(_ name: String, in panel: PanelState) throws -> Int {
        try XCTUnwrap(panel.items.firstIndex { $0.name == name })
    }

    private func selected(_ panel: PanelState) -> [String] {
        panel.items.filter { panel.selectedItems.contains($0.id) }.map(\.name)
    }

    func testFavoriteRestoresStartForShiftClickAndShiftArrows() async throws {
        _ = NSApplication.shared
        let panel = PanelState(path: root.path)
        let vc = PanelViewController(panelState: panel, side: .left)
        // Exercise the production list's hit testing and modifier handling offscreen.
        vc.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        vc.fileTableView.viewMode = .full
        vc.view.layoutSubtreeIfNeeded()
        let list = vc.fileTableView.body
        func click(_ name: String, shift: Bool = false) throws {
            let rect = list.geometry.rowRect(try row(name, in: panel), width: list.bounds.width)
            let point = list.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
                modifierFlags: shift ? .shift : [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            list.mouseDown(with: event)
        }
        let favorite = FavoriteItem(path: root.path)
        panel.openFavorite(favorite)
        try await waitForLoad(panel)
        try click("c")
        panel.openFavorite(FavoriteItem(path: root.appendingPathComponent("folder").path))
        try await waitForLoad(panel)
        panel.openFavorite(favorite)
        try await waitForLoad(panel)
        XCTAssertEqual(panel.currentItem?.name, "c")
        XCTAssertEqual(list.cursorIndex, try row("c", in: panel))
        try click("e", shift: true)
        XCTAssertEqual(selected(panel), ["c", "d", "e"])
        XCTAssertEqual(list.selectedItems, panel.selectedItems)
        vc.moveCursor(by: -1, extending: true)
        XCTAssertEqual(selected(panel), ["c", "d"])
        try click("b", shift: true)
        XCTAssertEqual(selected(panel), ["b", "c"])
    }

    func testHistoryAndParentNavigationStartNewRangesAtTheRestoredCursor() async throws {
        let panel = PanelState(path: root.path)
        panel.loadDirectory()
        try await waitForLoad(panel)
        panel.moveCursor(to: try row("d", in: panel), extendingSelection: false)
        panel.navigate(to: root.appendingPathComponent("folder").path)
        try await waitForLoad(panel)
        panel.goBack()
        try await waitForLoad(panel)
        XCTAssertEqual(panel.currentItem?.name, "d")
        panel.moveCursor(to: try row("b", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["b", "c", "d"])
        panel.goForward()
        try await waitForLoad(panel)
        panel.goUp()
        try await waitForLoad(panel)
        XCTAssertEqual(panel.currentItem?.name, "b")
        panel.moveCursor(to: try row("c", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["b", "c"])
    }

    func testRefreshAndSortPreserveTheFixedEndOfAnActiveRange() async throws {
        let panel = PanelState(path: root.path)
        panel.foldersFirst = true
        panel.loadDirectory()
        try await waitForLoad(panel)
        panel.moveCursor(to: try row("b", in: panel), extendingSelection: false)
        panel.moveCursor(to: try row("e", in: panel), extendingSelection: true)
        panel.toggleHidden()
        try await waitForLoad(panel)
        XCTAssertEqual(panel.currentItem?.name, "e")
        panel.moveCursor(to: try row("d", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["b", "c", "d"])
        panel.applySort(column: .name)
        panel.moveCursor(to: try row("c", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["c", "b"])
        panel.clearSelection()
        panel.moveCursor(to: try row("e", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["e", "d", "c"])
    }

    func testMissingAnchorFallsBackToCursorAfterRefresh() async throws {
        let panel = PanelState(path: root.path)
        panel.showHidden = true
        panel.loadDirectory()
        try await waitForLoad(panel)
        panel.moveCursor(to: try row(".hidden", in: panel), extendingSelection: false)
        panel.moveCursor(to: try row("d", in: panel), extendingSelection: true)
        panel.toggleHidden()
        try await waitForLoad(panel)
        panel.moveCursor(to: try row("e", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["d", "e"])
    }

    func testDeselectingByPatternEndsThePreviousRange() async throws {
        let panel = PanelState(path: root.path)
        panel.loadDirectory()
        try await waitForLoad(panel)
        panel.moveCursor(to: try row("b", in: panel), extendingSelection: false)
        panel.moveCursor(to: try row("d", in: panel), extendingSelection: true)
        panel.selectMatching(pattern: "*", select: false)
        panel.moveCursor(to: try row("e", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["d", "e"])
    }

    func testExplicitFocusRenameAndFilterResetTheRange() async throws {
        let panel = PanelState(path: root.path)
        panel.foldersFirst = true
        panel.pendingCursorName = "d"
        panel.loadDirectory()
        try await waitForLoad(panel)
        panel.moveCursor(to: try row("c", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["c", "d"])
        panel.applyLocalRename(oldPath: root.appendingPathComponent("c").path, to: "z")
        panel.moveCursor(to: try row("e", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["e", "z"])
        panel.applyFilter("a")
        XCTAssertEqual(panel.selectionAnchor, panel.cursorIndex)
        panel.applyFilter("")
        panel.moveCursor(to: try row("a", in: panel), extendingSelection: true)
        XCTAssertEqual(selected(panel), ["folder", "a"])
    }
}
