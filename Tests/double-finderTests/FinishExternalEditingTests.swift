import XCTest
@testable import double_finder

@MainActor
final class FinishExternalEditingTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let source: URL
        let workspace: ExternalFileWorkspace
        let local: URL
        let watcher: RemoteEditWatcher
    }

    private func fixture(upload: @escaping (String, String) async throws -> Void = { _, _ in }) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("df-finish-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("note.txt")
        try Data("original".utf8).write(to: source)
        let workspace = ExternalFileWorkspace(parentDirectory: root.appendingPathComponent("copies"))
        let local = try await workspace.materialize(FileContentRequest(
            reference: FileReference(endpointID: .remote("server"), path: source.path), size: 8, modified: Date()), using: LocalFS())
        let attrs = try FileManager.default.attributesOfItem(atPath: local.path)
        let watcher = RemoteEditWatcher()
        watcher.track(RemoteEditSession(tempPath: local.path, remotePath: source.path, serverLabel: "server",
                                       baselineModified: try XCTUnwrap(attrs[.modificationDate] as? Date),
                                       baselineSize: 8, upload: upload))
        return Fixture(root: root, source: source, workspace: workspace, local: local, watcher: watcher)
    }

    func testFinishUnchangedCopyOnlyRemovesSelectedFile() async throws {
        let f = try await fixture()
        let peer = try await f.workspace.materialize(FileContentRequest(
            reference: FileReference(endpointID: .remote("other"), path: f.source.path), size: 8, modified: Date()), using: LocalFS())
        let finished = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                       decide: { _ in XCTFail("Unchanged file prompted for upload"); return .cancel },
                                                       onError: { XCTFail("\($0)") })
        XCTAssertTrue(finished)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.local.path))
        XCTAssertEqual(try String(contentsOf: peer), "original")
        XCTAssertEqual(try String(contentsOf: f.source), "original")
        XCTAssertTrue(f.watcher.sessions.isEmpty)
        XCTAssertEqual(f.workspace.openCopies.map(\.localURL), [peer])
        try await f.workspace.cleanup()
    }

    func testUploadFinishesOnlySelectedSession() async throws {
        var uploaded: [String] = []
        let f = try await fixture { path, _ in uploaded.append(try String(contentsOfFile: path)) }
        let peer = f.root.appendingPathComponent("peer.txt")
        try Data("changed peer".utf8).write(to: peer)
        f.watcher.track(RemoteEditSession(tempPath: peer.path, remotePath: "/peer", serverLabel: "other",
                                         baselineModified: .distantPast, baselineSize: 1,
                                         upload: { _, _ in XCTFail("Uploaded unrelated session") }))
        try Data("selected edit".utf8).write(to: f.local)
        let finished = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                       decide: { session in
            XCTAssertEqual(session.tempPath, f.local.path)
            return .upload
        }, onError: { XCTFail("\($0)") })
        XCTAssertTrue(finished)
        XCTAssertEqual(uploaded, ["selected edit"])
        XCTAssertEqual(f.watcher.pendingChanges().map(\.tempPath), [peer.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.local.path))
        try await f.workspace.cleanup()
    }

    func testDiscardDeletesCopyWithoutUploading() async throws {
        let f = try await fixture { _, _ in XCTFail("Discard uploaded") }
        try Data("discard me".utf8).write(to: f.local)
        let finished = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                       decide: { _ in .discard }, onError: { XCTFail("\($0)") })
        XCTAssertTrue(finished)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.local.path))
        XCTAssertEqual(try String(contentsOf: f.source), "original")
        XCTAssertTrue(f.watcher.sessions.isEmpty)
        try await f.workspace.cleanup()
    }

    func testCancelAndUploadFailureKeepCopyAndTracking() async throws {
        let f = try await fixture { _, _ in throw CocoaError(.fileWriteNoPermission) }
        try Data("keep my edit".utf8).write(to: f.local)
        let cancelled = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                        decide: { _ in .cancel }, onError: { XCTFail("\($0)") })
        XCTAssertFalse(cancelled)
        var errors = 0
        let failed = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                     decide: { _ in .upload }, onError: { _ in errors += 1 })
        XCTAssertFalse(failed)
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(try String(contentsOf: f.local), "keep my edit")
        XCTAssertEqual(f.watcher.pendingChanges().map(\.tempPath), [f.local.path])
        try await f.workspace.cleanup()
    }

    func testSaveDuringUploadIsHandledBeforeDeleting() async throws {
        var uploads: [String] = []
        var local: URL?
        let f = try await fixture { path, _ in
            uploads.append(try String(contentsOfFile: path))
            if uploads.count == 1 { try Data("second longer edit".utf8).write(to: try XCTUnwrap(local)) }
        }
        local = f.local
        try Data("first edit".utf8).write(to: f.local)
        let finished = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                       decide: { _ in .upload }, onError: { XCTFail("\($0)") })
        XCTAssertTrue(finished)
        XCTAssertEqual(uploads, ["first edit", "second longer edit"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.local.path))
        try await f.workspace.cleanup()
    }

    func testDeletionFailurePreservesFileAndSession() async throws {
        let f = try await fixture()
        let parent = f.local.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        if FileManager.default.isWritableFile(atPath: parent.path) { throw XCTSkip("Permission denial unavailable") }
        var errors = 0
        let finished = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                       decide: { _ in .discard }, onError: { _ in errors += 1 })
        XCTAssertFalse(finished)
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(try String(contentsOf: f.local), "original")
        XCTAssertEqual(f.watcher.sessions.map(\.tempPath), [f.local.path])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        try await f.workspace.cleanup()
    }

    func testUnownedFileIsNeverDeleted() async throws {
        let f = try await fixture()
        var errors = 0
        let finished = await f.workspace.finishEditing(localURL: f.source, watcher: f.watcher,
                                                       decide: { _ in XCTFail(); return .discard }, onError: { _ in errors += 1 })
        XCTAssertFalse(finished)
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(try String(contentsOf: f.source), "original")
        XCTAssertEqual(try String(contentsOf: f.local), "original")
        try await f.workspace.cleanup()
    }

    func testCancelledTaskAndEditorSidecarsStaySafe() async throws {
        let f = try await fixture()
        let sidecar = f.local.deletingLastPathComponent().appendingPathComponent("note.txt.bak")
        try Data("editor backup".utf8).write(to: sidecar)
        let task = Task {
            await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                            decide: { _ in XCTFail(); return .discard }, onError: { XCTAssertTrue($0 is CancellationError) })
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertFalse(cancelled)
        XCTAssertEqual(try String(contentsOf: f.local), "original")
        XCTAssertEqual(f.watcher.sessions.count, 1)
        let finished = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                       decide: { _ in XCTFail(); return .discard }, onError: { XCTFail("\($0)") })
        XCTAssertTrue(finished)
        XCTAssertEqual(try String(contentsOf: sidecar), "editor backup")
        try await f.workspace.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
    }

    func testReadOnlyCopyRequiresExplicitDiscardOfSavedChanges() async throws {
        let f = try await fixture()
        // Read-only archive entries have a workspace copy but no upload session.
        f.watcher.forget(tempPath: f.local.path)
        try Data("only saved local edit".utf8).write(to: f.local)
        var prompts = 0
        let cancelled = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                        decide: { _ in prompts += 1; return .cancel }, onError: { XCTFail("\($0)") })
        XCTAssertFalse(cancelled)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(try String(contentsOf: f.local), "only saved local edit")
        let discarded = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                        decide: { _ in prompts += 1; return .discard }, onError: { XCTFail("\($0)") })
        XCTAssertTrue(discarded)
        XCTAssertEqual(prompts, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.local.path))
        try await f.workspace.cleanup()
    }

    func testReadOnlyCopyCannotBeUploadedOrSilentlyDeleted() async throws {
        let f = try await fixture()
        f.watcher.forget(tempPath: f.local.path)
        try Data("keep read-only edits".utf8).write(to: f.local)
        var errors = 0
        let finished = await f.workspace.finishEditing(localURL: f.local, watcher: f.watcher,
                                                       decide: { _ in .upload }, onError: { _ in errors += 1 })
        XCTAssertFalse(finished)
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(try String(contentsOf: f.local), "keep read-only edits")
        try await f.workspace.cleanup()
    }
}
