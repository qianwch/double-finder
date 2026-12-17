import AppKit
import XCTest
@testable import double_finder

/// One command list for toolbar, Settings ▸ Toolbar and the shortcut editor.
@MainActor
final class CommandRegistryTests: XCTestCase {

    func testMenuSymbolsRemainVisibleAfterRebuildingMenus() throws {
        let app = NSApplication.shared
        let previous = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer { (app.mainMenu, app.windowsMenu, app.helpMenu) = previous }

        let delegate = AppDelegate()
        delegate.rebuildMenus()
        let main = try XCTUnwrap(app.mainMenu)
        let file = try XCTUnwrap(main.item(withTitle: tr("File"))?.submenu)
        let tools = try XCTUnwrap(file.item(withTitle: tr("Tools"))?.submenu)
        let favorites = try XCTUnwrap(main.item(withTitle: tr("Favorites"))?.submenu)
        delegate.menuNeedsUpdate(favorites)

        for (menu, title) in [(file, "New Folder"), (file, "Tools"), (tools, "Split File…"),
                              (favorites, "Add Current Folder")] {
            let item = try XCTUnwrap(menu.item(withTitle: tr(title)), title)
            XCTAssertTrue(item.image?.isTemplate == true, title)
            if #available(macOS 27.0, *) {
                // The release SDK may predate NSMenuItem.ImageVisibility.visible (1).
                XCTAssertEqual(item.value(forKey: "preferredImageVisibility") as? Int, 1, title)
            }
        }
    }

    func testToolbarCommandsCarryCompleteMetadata() {
        for cmd in AppCommand.toolbarCommands {
            XCTAssertNotNil(cmd.toolbarID, "\(cmd)")
            XCTAssertNotNil(cmd.symbol, "\(cmd)")
            XCTAssertNotNil(cmd.toolbarTooltip, "\(cmd)")
        }
        // Commands without a button must not half-declare one.
        for cmd in AppCommand.allCases where cmd.toolbarID == nil {
            XCTAssertNil(cmd.symbol, "\(cmd)")
            XCTAssertNil(cmd.toolbarTooltip, "\(cmd)")
        }
        let ids = AppCommand.toolbarCommands.map { $0.toolbarID! }
        XCTAssertEqual(Set(ids).count, ids.count, "toolbar ids must be unique")
    }

    func testDefaultToolbarIsExactlyTheBuiltInCommands() {
        // The persisted default layout and the registry describe the same buttons,
        // in the same order — a new command must be added to both on purpose.
        XCTAssertEqual(ToolbarConfig.defaultIDs, AppCommand.toolbarCommands.map { $0.toolbarID! })
    }

    func testChoicesItemsAndBindablesAgree() {
        let choices = CommandRegistry.toolbarChoices
        let items = CommandRegistry.toolbarItems(runBuiltIn: { _ in }, runPlugin: { _ in })
        XCTAssertEqual(choices.map { $0.id }, items.map { $0.id })
        XCTAssertEqual(choices.map { $0.label }, items.map { $0.tooltip })
        XCTAssertTrue(CommandRegistry.bindable.contains(.builtIn(.openTerminal)))
        XCTAssertEqual(AppCommand.openTerminal.defaultHint, "⌘⇧T")
    }

    func testToolbarItemDispatchesThroughRunCommand() {
        var ran: [AppCommand] = []
        let items = CommandRegistry.toolbarItems(runBuiltIn: { ran.append($0) }, runPlugin: { _ in })
        items.first { $0.id == "terminal" }?.action()
        items.first { $0.id == "copy" }?.action()
        XCTAssertEqual(ran, [.openTerminal, .copy])
    }
}
