import XCTest
import AppKit
@testable import double_finder
import Darwin

final class MTPClaimTests: XCTestCase {
    func testVendoredBuildCanTakeOverOnTheClaimingHandle() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DF_TEST_VENDOR_MTP"] == "1")
        XCTAssertTrue(MTPClaim.supportsSeize)
    }

    private func makePhone(address: UInt8 = 2, index: Int = 0) -> AndroidDevice {
        AndroidDevice(vendor: "", product: "Phone", vendorID: 0x04e8, productID: 0x6860,
                      busLocation: 1, devNumber: address, rawIndex: index, usbSession: 100, mtpInterface: 0)
    }

    func testSameModelAndReusedUSBAddressDoNotAuthorizeTakeover() {
        let phone = makePhone()
        var other = makePhone(address: 3)
        XCTAssertFalse(phone.matches(other))
        other = phone
        other.usbSession = 101
        XCTAssertFalse(phone.matches(other))
        XCTAssertNotEqual(phone.sessionID, other.sessionID)
        other = phone
        other.mtpInterface = 1
        XCTAssertFalse(phone.matches(other))
        other = makePhone(index: 4)
        XCTAssertTrue(phone.matches(other))
    }

    func testOnlyKnownPIDOfAnotherProcessIsEligible() throws {
        let parse = USBOccupancy.Client.parse
        XCTAssertNil(parse("pid 12, Double Finder", 12))
        XCTAssertNil(parse("pid -1, ptpcamerad", 12))
        XCTAssertNil(parse("pid 0, Finder", 12))
        XCTAssertNil(parse("pid 1, launchd", 12))
        XCTAssertNil(parse("not a pid, Chrome", 12))
        let client = try XCTUnwrap(parse("pid 19, Double Finder", 12))
        XCTAssertEqual(client.pid, 19)
        XCTAssertEqual(client.name, "Double Finder")
    }

    func testReleaseRequiresUnchangedIdentityAndSelectedInterface() {
        let client = USBOccupancy.Client(pid: 27, name: "ptpcamerad")
        let target = MTPReleaseTarget(client: client, start: 500, path: "/usr/libexec/ptpcamerad")
        XCTAssertTrue(target.canRelease(current: target, clients: [client], regularApp: false))
        XCTAssertFalse(target.canRelease(current: target, clients: [], regularApp: true))
        let reused = MTPReleaseTarget(client: client, start: 501, path: target.path)
        XCTAssertFalse(target.canRelease(current: reused, clients: [client], regularApp: true))
        let impostor = MTPReleaseTarget(client: client, start: 500, path: "/tmp/ptpcamerad")
        XCTAssertFalse(impostor.canRelease(current: impostor, clients: [client], regularApp: false))
        let bg = MTPReleaseTarget(client: client, start: 500, path: "/opt/bin/adb")
        XCTAssertFalse(bg.canRelease(current: bg, clients: [client], regularApp: false))
    }

    func testBusyRetriesImmediatelyAfterReleaseButStopsOnSuccess() throws {
        var attempts = 0
        let value: Int = try MTPClaim.retry(afterRelease: true, wait: { _ in }) {
            attempts += 1
            if attempts < 4 { throw MTPBusy(clients: []) }
            return 42
        }
        XCTAssertEqual(value, 42)
        XCTAssertEqual(attempts, 4)
    }

    func testBusyRetriesAreBoundedAndReportLatestOwner() {
        var attempts = 0
        XCTAssertThrowsError(try MTPClaim.retry(afterRelease: false, wait: { _ in }) { () -> Int in
            attempts += 1
            throw MTPBusy(clients: [.init(pid: 77, name: "client-\(attempts)")])
        }) { error in
            XCTAssertEqual((error as? MTPBusy)?.clients.first?.name, "client-\(attempts)")
        }
        XCTAssertTrue((2...5).contains(attempts))
    }

    func testNeverRetryOnDisconnectLockOrCancellation() {
        for error in [MTPError.disconnected, MTPError.noStorage, MTPError.openFailed, CancellationError()] as [Error] {
            var attempts = 0
            XCTAssertThrowsError(try MTPClaim.retry(afterRelease: true, wait: { _ in }) { () -> Int in
                attempts += 1
                throw error
            })
            XCTAssertEqual(attempts, 1)
        }
    }

    @MainActor func testEndProcessRequiresAnotherConfirmationWithCancelDefault() throws {
        let owner = USBOccupancy.Client(pid: 27, name: "ptpcamerad")
        let target = MTPReleaseTarget(client: owner, start: 500, path: "/usr/libexec/ptpcamerad")
        let prompt = MTPConnectionAlerts.confirmExit(target)
        XCTAssertTrue(prompt.informativeText.contains("ptpcamerad"))
        XCTAssertTrue(prompt.informativeText.contains("27"))
        XCTAssertEqual(prompt.buttons.first?.title, tr("Cancel"))
        XCTAssertTrue(prompt.buttons[2].hasDestructiveAction)
        XCTAssertFalse(prompt.buttons[2].keyEquivalent == "\r")
        XCTAssertNil(MTPConnectionAlerts.exitChoice(.alertFirstButtonReturn))
        XCTAssertNil(MTPConnectionAlerts.exitChoice(.abort))
        XCTAssertEqual(MTPConnectionAlerts.exitChoice(.alertSecondButtonReturn), false)
        XCTAssertEqual(MTPConnectionAlerts.exitChoice(.alertThirdButtonReturn), true)
    }

    @MainActor func testNoActionableProcessDoesNotOfferQuit() {
        let alert = MTPConnectionAlerts.busy(device: makePhone(), clients: [], targets: [])
        XCTAssertFalse(alert.buttons.contains { $0.title == tr("Quit Process…") })
        XCTAssertNil(alert.accessoryView)
    }
}
