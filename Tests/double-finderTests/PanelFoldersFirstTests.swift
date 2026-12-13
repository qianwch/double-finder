import XCTest
@testable import double_finder

final class PanelFoldersFirstTests: XCTestCase {
    private let suite = "net.qian.double-finder.tests.folder-priority." + UUID().uuidString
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

    func testUnsetSidesUseLegacyPreferenceOrDefaultToFoldersFirst() {
        XCTAssertTrue(AppSettings.foldersFirst(for: .left, in: defaults))
        XCTAssertTrue(AppSettings.foldersFirst(for: .right, in: defaults))

        defaults.set(false, forKey: "FoldersFirst")
        XCTAssertFalse(AppSettings.foldersFirst(for: .left, in: defaults))
        XCTAssertFalse(AppSettings.foldersFirst(for: .right, in: defaults))
    }

    func testChangingOneSidePreservesTheOtherSideAndPersists() {
        defaults.set(false, forKey: "FoldersFirst")
        AppSettings.setFoldersFirst(true, for: .left, in: defaults)
        XCTAssertTrue(AppSettings.foldersFirst(for: .left, in: defaults))
        XCTAssertFalse(AppSettings.foldersFirst(for: .right, in: defaults))
        XCTAssertNil(defaults.object(forKey: "RightFoldersFirst"))
        XCTAssertFalse(defaults.bool(forKey: "FoldersFirst"))

        AppSettings.setFoldersFirst(true, for: .right, in: defaults)
        AppSettings.setFoldersFirst(false, for: .left, in: defaults)
        let restored = UserDefaults(suiteName: suite)!
        XCTAssertFalse(AppSettings.foldersFirst(for: .left, in: restored))
        XCTAssertTrue(AppSettings.foldersFirst(for: .right, in: restored))
    }

    func testGeneralResetRestoresBothSidesAndLegacyPreference() {
        for key in ["FoldersFirst", "LeftFoldersFirst", "RightFoldersFirst"] {
            defaults.set(false, forKey: key)
        }
        SettingsReset.reset(category: "general", in: defaults)

        for key in ["FoldersFirst", "LeftFoldersFirst", "RightFoldersFirst"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        XCTAssertTrue(AppSettings.foldersFirst(for: .left, in: defaults))
        XCTAssertTrue(AppSettings.foldersFirst(for: .right, in: defaults))
    }
}
