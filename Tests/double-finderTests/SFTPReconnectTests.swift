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

    func testPersistentDisconnectionStopsAfterOneReconnect() async {
        let finalError = NSError(domain: "SFTPFS", code: 255,
                                 userInfo: [NSLocalizedDescriptionKey: "Connection reset by peer"])
        let fs = InterruptedSFTPFS(failures: [connectionClosed, finalError, connectionClosed])
        do {
            _ = try await fs.listDirectory("/home/ubuntu")
            XCTFail("A disconnected server must report failure")
        } catch {
            XCTAssertEqual((error as NSError).localizedDescription, "Connection reset by peer")
        }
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

    override func sshChecked(_ command: String, cancellation: SSHProcessBox? = nil) throws -> String {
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
        return try super.sshChecked(command, cancellation: cancellation)
    }
}

/// Substitute only SSH transport; use the real listing, parsing and retry path.
private final class InterruptedSFTPFS: SFTPFS {
    private var failures: [NSError]
    private(set) var commands: [String] = []

    init(failures: [NSError]) {
        self.failures = failures
        super.init(connection: SFTPConnection(host: "fixture.invalid", user: "ubuntu"))
    }

    override func sshChecked(_ command: String, cancellation: SSHProcessBox? = nil) throws -> String {
        commands.append(command)
        if !failures.isEmpty { throw failures.removeFirst() }
        return "drwxr-xr-x 2 ubuntu ubuntu 4096 2026-12-01 21:40 recovered\n\0"
    }
}
