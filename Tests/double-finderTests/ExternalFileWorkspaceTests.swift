import XCTest
@testable import double_finder

@MainActor
final class ExternalFileWorkspaceTests: XCTestCase {
    func testReopenPreservesEditsAndEndpointsStayIsolated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source/note.txt")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: source)
        let workspace = ExternalFileWorkspace(parentDirectory: root)
        func request(_ endpoint: String) -> FileContentRequest {
            FileContentRequest(reference: FileReference(endpointID: .remote(endpoint), path: source.path),
                               size: 8, modified: Date(timeIntervalSince1970: 100))
        }
        let first = try await workspace.materialize(request("A"), using: LocalFS())
        try Data("edited locally".utf8).write(to: first)
        let reopened = try await workspace.materialize(request("A"), using: LocalFS(), preservingEditsAt: [first.path])
        let other = try await workspace.materialize(request("B"), using: LocalFS())
        XCTAssertEqual(first, reopened)
        XCTAssertEqual(try String(contentsOf: reopened), "edited locally")
        XCTAssertNotEqual(first, other)
        XCTAssertEqual(try String(contentsOf: other), "original")
        try await workspace.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(try String(contentsOf: source), "original")
    }

    func testReopenDownloadsChangedRemoteVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("note.txt")
        let reference = FileReference(endpointID: .remote("server"), path: source.path)
        let original = FileContentRequest(reference: reference, size: 3, modified: Date(timeIntervalSince1970: 100))
        let workspace = ExternalFileWorkspace(parentDirectory: root)
        try Data("old".utf8).write(to: source)
        let first = try await workspace.materialize(original, using: LocalFS())

        // SFTP ls reports minute precision, so a same-minute edit may only change size.
        try Data("new contents".utf8).write(to: source)
        let resized = FileContentRequest(reference: reference, size: 12, modified: original.modified)
        let second = try await workspace.materialize(resized, using: LocalFS())
        XCTAssertEqual(try String(contentsOf: second), "new contents")
        XCTAssertNotEqual(first, second, "A new URL makes external apps open the updated document")
        XCTAssertEqual(try String(contentsOf: first), "old", "Do not overwrite an already open document")

        try Data("next version".utf8).write(to: source)
        let retimed = FileContentRequest(reference: reference, size: 12, modified: original.modified.addingTimeInterval(60))
        let third = try await workspace.materialize(retimed, using: LocalFS())
        XCTAssertEqual(try String(contentsOf: third), "next version")
        XCTAssertNotEqual(second, third)
        try await workspace.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: third.path))
    }

    func testReopenReadsRemoteChangesWithIdenticalListingMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("note.txt")
        let request = FileContentRequest(reference: FileReference(endpointID: .remote("A"), path: source.path),
                                         size: 3, modified: Date(timeIntervalSince1970: 100))
        let workspace = ExternalFileWorkspace(parentDirectory: root)
        try Data("old".utf8).write(to: source)
        let first = try await workspace.materialize(request, using: LocalFS())
        // SFTP listings only expose minute precision; equal length edits can
        // have identical metadata even after a successful panel refresh.
        try Data("new".utf8).write(to: source)
        let reopened = try await workspace.materialize(request, using: LocalFS())
        XCTAssertEqual(try String(contentsOf: reopened), "new")
        XCTAssertNotEqual(first, reopened)
        try await workspace.cleanup()
    }

    func testLiveSFTPRefreshReopensCurrentBytesWithIdenticalMetadata() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTE_OPEN_LIVE"] == "1",
                          "set REMOTE_OPEN_LIVE=1 to run the live external-open test")
        let fs = SFTPFS(connection: SFTPConnection(host: "10.17.20.55", user: "ubuntu"))
        let remote = "/tmp/df-open-" + UUID().uuidString
        let path = remote + "/note.txt"
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        let workspace = ExternalFileWorkspace(parentDirectory: local)
        func request() async throws -> FileContentRequest {
            let items = try await fs.listDirectory(remote)
            let item = try XCTUnwrap(items.first { $0.name == "note.txt" })
            return FileContentRequest(reference: FileReference(endpointID: .remote("sftp-live"), path: path),
                                      size: item.size, modified: item.modified)
        }
        do {
            _ = try await fs.runCheckedCommand("mkdir -- \(SFTPFS.shellQuote(remote)) && printf old > \(SFTPFS.shellQuote(path)) && touch -t 202612012100 \(SFTPFS.shellQuote(path))")
            let initial = try await request()
            let first = try await workspace.materialize(initial, using: fs)
            _ = try await fs.runCheckedCommand("printf new > \(SFTPFS.shellQuote(path)) && touch -t 202612012100 \(SFTPFS.shellQuote(path))")
            let refreshed = try await request()
            XCTAssertEqual(initial.size, refreshed.size)
            XCTAssertEqual(initial.modified, refreshed.modified)
            let reopened = try await workspace.materialize(refreshed, using: fs)
            XCTAssertEqual(try String(contentsOf: reopened), "new")
            XCTAssertEqual(try String(contentsOf: first), "old")
            XCTAssertNotEqual(first, reopened)
        } catch {
            _ = try await fs.runCheckedCommand("rm -rf -- \(SFTPFS.shellQuote(remote))")
            try await workspace.cleanup()
            throw error
        }
        _ = try await fs.runCheckedCommand("rm -rf -- \(SFTPFS.shellQuote(remote))")
        try await workspace.cleanup()
    }

    func testRemoteRefreshPreservesPendingEditsUntilResolved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("note.txt")
        try Data("original".utf8).write(to: source)
        let reference = FileReference(endpointID: .remote("server"), path: source.path)
        let original = FileContentRequest(reference: reference, size: 8, modified: Date(timeIntervalSince1970: 100))
        let updated = FileContentRequest(reference: reference, size: 14, modified: original.modified.addingTimeInterval(60))
        let workspace = ExternalFileWorkspace(parentDirectory: root)
        let first = try await workspace.materialize(original, using: LocalFS())
        let attrs = try FileManager.default.attributesOfItem(atPath: first.path)
        let watcher = RemoteEditWatcher()
        watcher.track(RemoteEditSession(tempPath: first.path, remotePath: source.path, serverLabel: "server",
                                        baselineModified: try XCTUnwrap(attrs[.modificationDate] as? Date),
                                        baselineSize: 8, upload: { _, _ in }))
        try Data("local edit".utf8).write(to: first)
        try Data("remote updated".utf8).write(to: source)
        let pending = Set(watcher.pendingChanges().map(\.tempPath))
        XCTAssertEqual(workspace.existingCopy(for: updated, preservingEditsAt: pending), first)
        let preserved = try await workspace.materialize(updated, using: LocalFS(), preservingEditsAt: pending)
        XCTAssertEqual(try String(contentsOf: preserved), "local edit")
        XCTAssertEqual(preserved, first)

        // Once the existing write-back workflow resolves the local edits, a
        // refreshed remote version must no longer be hidden by that copy.
        let resolved = await watcher.resolveChanges(decide: { _ in .discard }, onError: { _ in XCTFail() })
        XCTAssertTrue(resolved)
        let current = try await workspace.materialize(updated, using: LocalFS(),
                                                      preservingEditsAt: Set(watcher.pendingChanges().map(\.tempPath)))
        XCTAssertEqual(try String(contentsOf: current), "remote updated")
        XCTAssertNotEqual(current, first)
        XCTAssertEqual(try String(contentsOf: first), "local edit")
        try await workspace.cleanup()
    }

    func testReopenPreservesEditsSavedToAnEarlierOpenCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("note.txt")
        try Data("original".utf8).write(to: source)
        let request = FileContentRequest(reference: FileReference(endpointID: .remote("A"), path: source.path),
                                         size: 8, modified: Date(timeIntervalSince1970: 100))
        let workspace = ExternalFileWorkspace(parentDirectory: root)
        let first = try await workspace.materialize(request, using: LocalFS())
        let second = try await workspace.materialize(request, using: LocalFS())
        XCTAssertNotEqual(first, second)
        try Data("saved to earlier window".utf8).write(to: first)
        let reopened = try await workspace.materialize(request, using: LocalFS(), preservingEditsAt: [first.path])
        XCTAssertEqual(reopened, first)
        XCTAssertEqual(try String(contentsOf: reopened), "saved to earlier window")
        try await workspace.cleanup()
    }

    func testFailedRefreshDoesNotOpenStaleCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("note.txt")
        try Data("original".utf8).write(to: source)
        let original = FileContentRequest(reference: FileReference(endpointID: .remote("A"), path: source.path),
                                          size: 8, modified: Date(timeIntervalSince1970: 100))
        let updated = FileContentRequest(reference: original.reference, size: 9, modified: original.modified)
        let workspace = ExternalFileWorkspace(parentDirectory: root)
        let first = try await workspace.materialize(original, using: LocalFS())
        try FileManager.default.removeItem(at: source)
        do { _ = try await workspace.materialize(updated, using: LocalFS()); XCTFail("Failed refresh reused stale bytes") }
        catch {}
        XCTAssertNil(workspace.existingCopy(for: updated))
        XCTAssertEqual(try String(contentsOf: first), "original")
        try await workspace.cleanup()
    }

    func testCleanupOnlyRemovesThisRunAndPreventsLateDownloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: source)
        let request = FileContentRequest(reference: FileReference(endpointID: .remote("A"), path: source.path), size: 5, modified: Date())
        let one = ExternalFileWorkspace(parentDirectory: root)
        let two = ExternalFileWorkspace(parentDirectory: root)
        let a = try await one.materialize(request, using: LocalFS())
        let b = try await two.materialize(request, using: LocalFS())
        try await one.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertEqual(try String(contentsOf: b), "hello")
        do { _ = try await one.materialize(request, using: LocalFS()); XCTFail("Closed workspace accepted a download") }
        catch {}
        try await two.cleanup()
    }

    func testCleanupFailureStillClosesWorkspaceAfterExitWasCommitted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: source)
        let request = FileContentRequest(reference: FileReference(endpointID: .remote("A"), path: source.path), size: 5, modified: Date())
        let workspace = ExternalFileWorkspace(parentDirectory: root)
        _ = try await workspace.materialize(request, using: LocalFS())
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: workspace.rootDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspace.rootDirectory.path) }
        if FileManager.default.isWritableFile(atPath: workspace.rootDirectory.path) {
            throw XCTSkip("Permission denial unavailable for this user")
        }
        do { try await workspace.cleanup(); XCTFail("Cleanup unexpectedly succeeded") } catch {}
        do { _ = try await workspace.materialize(request, using: LocalFS()); XCTFail("Reopened a partially cleaned workspace") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try String(contentsOf: source), "hello")
    }

    func testFailedOrCancelledDownloadLeavesNoTemporaryCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = ExternalFileWorkspace(parentDirectory: root)
        let request = FileContentRequest(reference: FileReference(endpointID: .remote("A"), path: root.appendingPathComponent("missing").path), size: 1, modified: Date())
        do { _ = try await workspace.materialize(request, using: LocalFS()); XCTFail("Missing file opened") }
        catch {}
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: workspace.rootDirectory.path)) ?? [], [])
        let task = Task { try await workspace.materialize(request, using: LocalFS()) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled download opened") }
        catch is CancellationError {}
        XCTAssertFalse(workspace.hasActiveLoads)
        try await workspace.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.rootDirectory.path))
    }
}
