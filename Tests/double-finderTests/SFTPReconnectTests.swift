import XCTest
@testable import double_finder

final class SFTPReconnectTests: XCTestCase {
    func testDirectoryListingReconnectsAfterProxyCloses() async throws {
        let fs = InterruptedSFTPFS(failures: [connectionClosed])
        let items = try await fs.listDirectory("/home/ubuntu")
        XCTAssertEqual(items.map(\.path), ["/home/ubuntu/recovered"])
        XCTAssertEqual(fs.commands.count, 2)
        XCTAssertEqual(Set(fs.commands).count, 1, "Reconnect must reopen the requested directory")
    }

    func testTwoConsecutiveProxyDisconnectsRecoverWithoutLeavingDirectory() async throws {
        let fs = InterruptedSFTPFS(failures: [connectionClosed, connectionClosed])
        let start = ContinuousClock.now
        let items = try await fs.listDirectory("/work/reports")
        XCTAssertEqual(items.map(\.path), ["/work/reports/recovered"])
        XCTAssertEqual(Set(fs.commands).count, 1)
        XCTAssertEqual(fs.commands.count, 3)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(500),
                                    "Back-to-back reconnects hit the same short outage")
    }

    func testPersistentDisconnectionStopsAndReportsLastFailure() async {
        let finalError = NSError(domain: "SFTPFS", code: 255,
                                 userInfo: [NSLocalizedDescriptionKey: "Connection reset by peer"])
        let fs = InterruptedSFTPFS(failures: [connectionClosed, connectionClosed, finalError])
        do {
            _ = try await fs.listDirectory("/home/ubuntu")
            XCTFail("A disconnected server must report failure")
        } catch {
            XCTAssertEqual((error as NSError).localizedDescription, "Connection reset by peer")
        }
        XCTAssertEqual(fs.commands.count, 3)
    }

    func testCancellationDuringReconnectDoesNotStartAnotherSSH() async {
        let failed = expectation(description: "first listing attempted")
        let fs = InterruptedSFTPFS(failures: [connectionClosed])
        fs.onFirstAttempt = { failed.fulfill() }
        let task = Task { try await fs.listDirectory("/home/ubuntu") }
        await fulfillment(of: [failed], timeout: 3)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("A cancelled listing must not succeed")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(fs.commands.count, 1)
    }

    func testProxyAuthenticationErrorWinsOverFollowingTransportMessage() async {
        let message = "jump: Permission denied (publickey).\nConnection closed by UNKNOWN port 65535"
        let failure = NSError(domain: "SFTPFS", code: 255, userInfo: [NSLocalizedDescriptionKey: message])
        let fs = InterruptedSFTPFS(failures: [failure])
        do {
            _ = try await fs.listDirectory("/work")
            XCTFail("Failed authentication must stop immediately")
        } catch { XCTAssertEqual(error.localizedDescription, message) }
        XCTAssertEqual(fs.commands.count, 1)
    }

    @MainActor
    func testPanelRetainsBrowsingConnectionOnlyForSameSession() {
        let panel = PanelState(path: "/")
        let connection = SFTPConnection(host: "fixture.invalid", user: "test")
        panel.remote = .sftp(connection)
        let first = panel.fs as? SFTPFS
        XCTAssertNotNil(first)
        panel.currentPath = "/subfolder"
        XCTAssertTrue(first === (panel.fs as? SFTPFS))
        panel.remote = .sftp(SFTPConnection(host: "fixture.invalid", user: "test", keyPath: "/new-key"))
        XCTAssertFalse(first === (panel.fs as? SFTPFS))
        panel.remote = nil
        panel.remote = .sftp(connection)
        XCTAssertFalse(first === (panel.fs as? SFTPFS))
    }

    @MainActor
    func testFailedRefreshPreservesAlreadyListedSFTPLocation() async {
        let fs = InterruptedSFTPFS(failures: [])
        let panel = BrowsingPanel(fs: fs)
        let loaded = expectation(description: "initial listing")
        panel.onChange = { loaded.fulfill() }
        panel.loadDirectory()
        await fulfillment(of: [loaded], timeout: 3)
        panel.onChange = nil
        let failed = expectation(description: "refresh failure reported")
        panel.onError = { _ in failed.fulfill() }
        fs.failNextListing()
        panel.refresh()
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertNotNil(panel.sftp)
        XCTAssertEqual(panel.currentPath, "/remote")
        XCTAssertEqual(panel.items.last?.path, "/remote/recovered")
    }

    @MainActor
    func testFailedBackNavigationKeepsLastSuccessfulDirectory() async {
        let fs = InterruptedSFTPFS(failures: [])
        let panel = BrowsingPanel(fs: fs)
        let loaded = expectation(description: "subdirectory listed")
        panel.onChange = { loaded.fulfill() }
        panel.navigate(to: "/remote/subdir")
        await fulfillment(of: [loaded], timeout: 3)
        panel.onChange = nil
        let failed = expectation(description: "navigation failure reported")
        panel.onError = { _ in failed.fulfill() }
        fs.failNextListing()
        panel.goBack()
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertNotNil(panel.sftp)
        XCTAssertEqual(panel.currentPath, "/remote/subdir")
        XCTAssertEqual(panel.historyIndex, 1)
        XCTAssertEqual(panel.items.last?.path, "/remote/subdir/recovered")
    }

    func testOpenSSHRouteSelectionAndPrivateChannelLifetime() throws {
        // -G prints the effective configuration without making a connection.
        let base = ["-F", "/dev/null"]
        let target = ["test@target.invalid", "true"]
        XCTAssertNil(SSHListingTransport().channel(for: base + target))
        let proxy = base + ["-o", "ProxyCommand=false"]
        let managed = proxy + ["-o", "ControlMaster=auto", "-S", "/tmp/example-%C"] + target
        XCTAssertNil(SSHListingTransport().channel(for: managed))

        try XCTSkipUnless(SSHListingTransport.Channel() != nil,
                          "OpenSSH requires a short control socket path in a safe temporary directory")
        let browser = SSHListingTransport()
        let first = try XCTUnwrap(browser.channel(for: proxy + target))
        XCTAssertTrue(browser.channel(for: proxy + target) === first)
        browser.retire(first)
        let second = try XCTUnwrap(browser.channel(for: proxy + target))
        XCTAssertNotEqual(first.options, second.options)
        browser.retire(first) // A late failure must not retire a newer connection.
        XCTAssertTrue(browser.channel(for: proxy + target) === second)
        let jump = try XCTUnwrap(SSHListingTransport().channel(for: base + ["-J", "jump.invalid"] + target))
        XCTAssertNotEqual(second.options, jump.options)
    }

    func testOpenSSHMasterDisconnectReconnects() async throws {
        let failure = NSError(domain: "SFTPFS", code: 255,
                              userInfo: [NSLocalizedDescriptionKey: "Control master terminated unexpectedly"])
        let fs = InterruptedSFTPFS(failures: [failure])
        let items = try await fs.listDirectory("/work")
        XCTAssertEqual(items.map(\.path), ["/work/recovered"])
    }

    @MainActor
    func testNewNavigationCancelsStaleFolderReconnect() async {
        let fs = InterruptedSFTPFS(failures: [connectionClosed])
        let panel = BrowsingPanel(fs: fs)
        let first = expectation(description: "first path requested")
        fs.onFirstAttempt = { first.fulfill() }
        let loaded = expectation(description: "latest path loaded")
        panel.onChange = { loaded.fulfill() }
        panel.onError = { error in XCTFail("Superseded load raised an alert: \(error)") }
        panel.loadDirectory()
        await fulfillment(of: [first], timeout: 3)
        panel.navigate(to: "/remote/next")
        await fulfillment(of: [loaded], timeout: 3)
        XCTAssertEqual(panel.items.last?.path, "/remote/next/recovered")
        XCTAssertEqual(fs.commands.count, 2)
    }

    func testOtherTransportFailuresReconnect() async throws {
        for message in ["Connection reset by peer", "client_loop: send disconnect: Broken pipe",
                        "ssh: connect to host fixture port 22: Connection timed out",
                        "Operation timed out", "Connection refused", "No route to host",
                        "Network is unreachable", "mux_client_request_session: session request failed"] {
            let failure = NSError(domain: "SFTPFS", code: 255,
                                  userInfo: [NSLocalizedDescriptionKey: message])
            let fs = InterruptedSFTPFS(failures: [failure])
            let items = try await fs.listDirectory("/home/ubuntu")
            XCTAssertEqual(items.map(\.name), ["recovered"], message)
            XCTAssertEqual(fs.commands.count, 2, message)
        }
    }

    /// Read-only live check: generate the actual OpenSSH ProxyCommand error,
    /// then let production SSH reconnect through the user's normal config.
    func testLiveListingReconnectsAfterProxyFailure() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SFTP_RECONNECT_LIVE"] == "1",
                          "set SFTP_RECONNECT_LIVE=1 to run the live reconnect test")
        let fs = BrokenProxyOnceSFTPFS(connection: SFTPConnection(host: "10.17.20.55", user: "ubuntu"))
        let items = try await fs.listDirectory("/")
        XCTAssertTrue(items.contains { $0.name == "usr" && $0.isDirectory })
        XCTAssertEqual(fs.attempts, 2)
    }

    func testPermanentFailuresAreNotRetried() async {
        for (status, message) in [(2, "ls: Permission denied"), (2, "ls: No such file or directory"),
                                  (255, "ubuntu@host: Permission denied (publickey)."),
                                  (255, "Could not resolve hostname missing.invalid: nodename nor servname provided")] {
            let failure = NSError(domain: "SFTPFS", code: status,
                                  userInfo: [NSLocalizedDescriptionKey: message])
            let fs = InterruptedSFTPFS(failures: [failure])
            do {
                _ = try await fs.listDirectory("/home/ubuntu")
                XCTFail("Permanent failure must be reported: \(message)")
            } catch {
                XCTAssertEqual((error as NSError).localizedDescription, message)
            }
            XCTAssertEqual(fs.commands.count, 1)
        }
    }

    func testWriteCommandIsNeverReplayedAfterConnectionCloses() async {
        let fs = InterruptedSFTPFS(failures: [connectionClosed])
        do {
            try await fs.serverTransfer(from: "/source", toDir: "/destination", move: true)
            XCTFail("A failed move must report the failure")
        } catch {
            XCTAssertEqual((error as NSError).code, 255)
        }
        XCTAssertEqual(fs.commands.count, 1)
    }

    private var connectionClosed: NSError {
        NSError(domain: "SFTPFS", code: 255,
                userInfo: [NSLocalizedDescriptionKey: "Connection closed by UNKNOWN port 65535"])
    }
}

private final class BrokenProxyOnceSFTPFS: SFTPFS {
    private(set) var attempts = 0

    override func sshChecked(_ command: String, cancellation: SSHProcessBox? = nil, listing: Bool = false) throws -> String {
        attempts += 1
        if attempts == 1 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ["-F", "/dev/null", "-o", "BatchMode=yes", "-o", "ProxyCommand=false",
                                 "ubuntu@fixture.invalid", command]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            let stderr = Pipe()
            process.standardError = stderr
            try process.run()
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            throw NSError(domain: "SFTPFS", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
        }
        return try super.sshChecked(command, cancellation: cancellation, listing: listing)
    }
}

@MainActor
private final class BrowsingPanel: PanelState {
    let browser: SFTPFS
    override var fs: VirtualFS { isRemote ? browser : super.fs }

    init(fs: SFTPFS) {
        browser = fs
        super.init(path: "/remote")
        remote = .sftp(fs.connection)
    }
}

/// Substitute only SSH transport; use the real listing, parsing and retry path.
private final class InterruptedSFTPFS: SFTPFS {
    func failNextListing() {
        failures.append(NSError(domain: "SFTPFS", code: 2, userInfo: [NSLocalizedDescriptionKey: "ls: denied"]))
    }

    var onFirstAttempt: (() -> Void)?
    private var failures: [NSError]
    private(set) var commands: [String] = []

    init(failures: [NSError]) {
        self.failures = failures
        super.init(connection: SFTPConnection(host: "fixture.invalid", user: "ubuntu"))
    }

    override func sshChecked(_ command: String, cancellation: SSHProcessBox? = nil, listing: Bool = false) throws -> String {
        commands.append(command)
        if commands.count == 1 { onFirstAttempt?() }
        if !failures.isEmpty { throw failures.removeFirst() }
        return "drwxr-xr-x 2 ubuntu ubuntu 4096 2026-12-01 21:40 recovered\n\0"
    }
}
