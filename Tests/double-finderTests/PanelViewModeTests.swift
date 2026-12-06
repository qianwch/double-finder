import XCTest
@testable import double_finder

final class PanelViewModeTests: XCTestCase {
    private let suite = "net.qian.double-finder.tests.view-mode." + UUID().uuidString
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    func testEachSideKeepsItsModeWhenTheOtherSideChanges() {
        defaults.set(FileViewMode.brief.rawValue, forKey: "ViewMode")
        XCTAssertEqual(AppSettings.viewMode(for: .left, in: defaults), .brief)
        XCTAssertEqual(AppSettings.viewMode(for: .right, in: defaults), .brief)

        AppSettings.setViewMode(.thumbnails, for: .right, in: defaults)
        XCTAssertEqual(AppSettings.viewMode(for: .left, in: defaults), .brief)
        XCTAssertNil(defaults.object(forKey: "LeftViewMode"))
        XCTAssertEqual(defaults.integer(forKey: "ViewMode"), FileViewMode.brief.rawValue)

        AppSettings.setViewMode(.full, for: .left, in: defaults)
        let restored = UserDefaults(suiteName: suite)!
        XCTAssertEqual(AppSettings.viewMode(for: .left, in: restored), .full)
        XCTAssertEqual(AppSettings.viewMode(for: .right, in: restored), .thumbnails)
    }

    func testInvalidSideModeFallsBackToLegacyThenToFullDetails() {
        defaults.set(45, forKey: "LeftViewMode")
        defaults.set(FileViewMode.thumbnails.rawValue, forKey: "ViewMode")
        XCTAssertEqual(AppSettings.viewMode(for: .left, in: defaults), .thumbnails)

        defaults.set(-1, forKey: "ViewMode")
        XCTAssertEqual(AppSettings.viewMode(for: .left, in: defaults), .full)
        XCTAssertEqual(AppSettings.viewMode(for: .right, in: defaults), .full)
    }

    func testGeneralResetClearsBothSidesAndLegacyMode() {
        defaults.set(1, forKey: "ViewMode")
        defaults.set(2, forKey: "LeftViewMode")
        defaults.set(0, forKey: "RightViewMode")

        SettingsReset.reset(category: "general", in: defaults)

        for key in ["ViewMode", "LeftViewMode", "RightViewMode"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
    }
}
