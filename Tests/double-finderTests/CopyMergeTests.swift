import XCTest
@testable import double_finder

@MainActor
final class CopyMergeTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var src: URL { root.appendingPathComponent("source") }
    private var dst: URL { root.appendingPathComponent("destination") }

    override func setUp() async throws {
        for url in [src, dst] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    private func write(_ base: URL, _ relative: String, _ text: String) throws {
        let url = base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ relative: String) throws -> String {
        try String(contentsOf: dst.appendingPathComponent(relative), encoding: .utf8)
    }

    private func input(renameTo: String? = nil) async throws -> TransferPlan {
        let items = try await LocalFS().listDirectory(src.path)
        return TransferPlan(items: items, destination: dst.path, renameTo: renameTo)
    }

    @discardableResult
    private func run(_ plan: TransferPlan, using provider: TransferProvider = LocalCopyProvider(srcFS: LocalFS(), archiveRoot: false),
                     failures: Int = 0) async -> FileOperation {
        let op = provider.makeOperation(plan)
        let finished = expectation(description: "Copy completed")
        op.onComplete = { finished.fulfill() }
        op.start()
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertEqual(op.failures.count, failures, "\(op.failures)")
        return op
    }

    func testMatchingFoldersMergeWithoutPromptIncludingHiddenAndEmptyEntries() async throws {
        try write(src, "2026/04/.hidden", "new")
        try write(dst, "2026/04/only-at-destination", "keep")
        try FileManager.default.createDirectory(at: src.appendingPathComponent("2026/04/empty"), withIntermediateDirectories: false)
        let plan = try await input().resolvingCopies(from: LocalFS(), to: .local) { _ in
            XCTFail("Matching folders are not conflicts")
            return .cancel
        }
        let op = await run(plan)
        XCTAssertEqual(try read("2026/04/only-at-destination"), "keep")
        XCTAssertEqual(try read("2026/04/.hidden"), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("2026/04/empty").path))
        XCTAssertEqual(op.transferredBytes, 3)
        XCTAssertEqual(op.totalBytes, 3)
    }

    func testIndividualChoicesAreScopedToTheWholeRelativePath() async throws {
        for name in ["a/file", "b/file", "file"] {
            try write(src, name, "new")
            try write(dst, name, "old")
        }
        var asked = Set<String>()
        let plan = try await input().resolvingCopies(from: LocalFS(), to: .local) { conflict in
            XCTAssertTrue(conflict.canOverwrite)
            asked.insert(conflict.relativePath)
            return conflict.relativePath == "a/file" ? .overwrite : .skip
        }
        XCTAssertEqual(asked, ["a/file", "b/file", "file"])
        let op = await run(plan)
        XCTAssertEqual(try read("a/file"), "new")
        XCTAssertEqual(try read("b/file"), "old")
        XCTAssertEqual(try read("file"), "old")
        XCTAssertEqual(op.totalBytes, 3)
    }

    func testAllChoicesCoverRemainingFoldersButDoNotPersistAcrossCopies() async throws {
        for name in ["a/file", "b/file", "root"] {
            try write(src, name, "new")
            try write(dst, name, "old")
        }
        try write(src, "b/added", "add")
        try write(dst, "a/extra", "keep")
        for choice in [TransferPlan.Choice.skipAll, .overwriteAll] {
            var calls = 0
            let plan = try await input().resolvingCopies(from: LocalFS(), to: .local) { _ in
                calls += 1
                return choice
            }
            XCTAssertEqual(calls, 1)
            let op = await run(plan)
            XCTAssertEqual(op.transferredBytes, choice == .skipAll ? 3 : 12)
            XCTAssertEqual(try read("a/extra"), "keep")
            XCTAssertEqual(try read("b/added"), "add")
            for name in ["a/file", "b/file", "root"] {
                XCTAssertEqual(try read(name), choice == .skipAll ? "old" : "new")
            }
        }
    }

    func testPlanOnlyCancellationDoesNotDispatchAnyFiles() async throws {
        for name in ["file", "nested/file"] {
            try write(src, name, "new")
            try write(dst, name, "old")
        }
        try write(src, "added", "add")
        var calls = 0
        do {
            _ = try await input().resolvingCopies(from: LocalFS(), to: .local) { _ in
                calls += 1
                return calls == 1 ? .overwrite : .cancel
            }
            XCTFail("Cancel must not return a partial plan")
        } catch is CancellationError {}
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(try read("file"), "old")
        XCTAssertEqual(try read("nested/file"), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("added").path))
    }

    func testOverwriteAllCannotReplaceDirectoryOrTraverseDestinationLink() async throws {
        try write(src, "file", "new")
        try write(dst, "file", "old")
        try write(src, "dir/mixed", "new")
        try write(dst, "dir/mixed/keep", "keep")
        try write(src, "dir/link/file", "new")
        try write(dst, "elsewhere/file", "old")
        try FileManager.default.createSymbolicLink(atPath: dst.appendingPathComponent("dir/link").path,
                                                   withDestinationPath: "../elsewhere")
        var blocked = Set<String>()
        let plan = try await input().resolvingCopies(from: LocalFS(), to: .local) { conflict in
            if conflict.canOverwrite { return .overwriteAll }
            blocked.insert(conflict.relativePath)
            return .skip
        }
        XCTAssertEqual(blocked, ["dir/mixed", "dir/link"])
        await run(plan)
        XCTAssertEqual(try read("file"), "new")
        XCTAssertEqual(try read("dir/mixed/keep"), "keep")
        XCTAssertEqual(try read("elsewhere/file"), "old")
    }

    func testExpandedSelectionKeepsOriginalCommonAncestorAfterSkip() async throws {
        try write(src, "one/file", "new")
        try write(src, "two/file", "new")
        try write(dst, "two/file", "old")
        let items = try ["one/file", "two/file"].map { name -> FileItem in
            var item = try XCTUnwrap(MainViewController.localItem(at: src.appendingPathComponent(name).path))
            item.depth = 1
            return item
        }
        let plan = try await TransferPlan(items: items, destination: dst.path)
            .resolvingCopies(from: LocalFS(), to: .local, preserveHierarchy: true) {
                XCTAssertEqual($0.relativePath, "two/file")
                return .skip
            }
        await run(plan)
        XCTAssertEqual(try read("one/file"), "new")
        XCTAssertEqual(try read("two/file"), "old")
    }

    func testQueuedCopyRefusesUnapprovedReplacement() async throws {
        try write(src, "dir/file", "new")
        try write(dst, "dir/keep", "keep")
        let plan = try await input().resolvingCopies(from: LocalFS(), to: .local) { _ in .cancel }
        try write(dst, "dir/file", "arrived later")
        await run(plan, failures: 1)
        XCTAssertEqual(try read("dir/file"), "arrived later")
    }

    func testQueuedMergeDoesNotFollowReplacedParent() async throws {
        try write(src, "dir/nested/file", "new")
        try write(dst, "dir/nested/extra", "keep")
        let plan = try await input().resolvingCopies(from: LocalFS(), to: .local) { _ in .cancel }
        let folder = dst.appendingPathComponent("dir")
        let moved = dst.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        await run(plan, failures: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.appendingPathComponent("nested/file").path))
        XCTAssertEqual(try read("moved/nested/extra"), "keep")
    }

    func testSameLeafInFlatSelectionHasOneWriter() async throws {
        try write(src, "one/file", "first")
        try write(src, "two/file", "second")
        let items = try ["one/file", "two/file"].map {
            try XCTUnwrap(MainViewController.localItem(at: src.appendingPathComponent($0).path))
        }
        var asked: [String] = []
        let plan = try await TransferPlan(items: items, destination: dst.path)
            .resolvingCopies(from: LocalFS(), to: .local) {
                asked.append($0.relativePath)
                return .overwrite
            }
        XCTAssertEqual(asked, ["file"])
        XCTAssertEqual(plan.items.count, 1)
        await run(plan)
        XCTAssertEqual(try read("file"), "second")
    }

    func testSkipAllPreservesEarlierOverwriteAndSkipsLateCollision() async throws {
        for file in ["one", "two"] {
            try write(src, file, "new")
            try write(dst, file, "old")
        }
        try write(src, "extra", "source")
        let items = try await LocalFS().listDirectory(src.path).sorted { $0.name < $1.name }
        let plan = try await TransferPlan(items: items, destination: dst.path)
            .resolvingCopies(from: LocalFS(), to: .local) { $0.relativePath == "one" ? .overwrite : .skipAll }
        try write(dst, "extra", "late")
        let op = await run(plan)
        XCTAssertEqual(try read("one"), "new")
        XCTAssertEqual(try read("two"), "old")
        XCTAssertEqual(try read("extra"), "late")
        XCTAssertEqual(op.totalBytes, 3)
        XCTAssertEqual(op.transferredBytes, 3)
    }

    func testNestedListingFailureStopsPreparation() async throws {
        final class DeniedFS: LocalFS {
            override func listDirectory(_ path: String) async throws -> [FileItem] {
                if path.hasSuffix("/dir") { throw CocoaError(.fileReadNoPermission) }
                return try await super.listDirectory(path)
            }
        }
        try write(src, "dir/file", "new")
        try write(dst, "dir/file", "old")
        do {
            _ = try await input().resolvingCopies(from: LocalFS(), to: .remote(DeniedFS())) { _ in
                XCTFail("An unreadable directory is not a file conflict")
                return .overwriteAll
            }
            XCTFail("Copying must stop if the destination listing fails")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
    }

    func testArchiveMergeExtractsOnlyApprovedEntries() async throws {
        try write(src, "2026/a/file", "new")
        try write(src, "2026/b/file", "new")
        try write(dst, "2026/a/file", "old")
        try write(dst, "2026/b/file", "old")
        try write(dst, "2026/extra", "keep")
        let archive = root.appendingPathComponent("test.zip").path
        try await LocalFS().createArchive(sources: [src.appendingPathComponent("2026").path],
                                          to: archive, format: .zip, level: 0, password: nil)
        let fs = ZipFS(archivePath: archive)
        let items = try await fs.listDirectory(archive)
        let plan = try await TransferPlan(items: items, destination: dst.path)
            .resolvingCopies(from: fs, to: .local, preserveHierarchy: true) {
                $0.relativePath == "2026/a/file" ? .overwrite : .skip
            }
        await run(plan, using: LocalCopyProvider(srcFS: fs, archiveRoot: true))
        XCTAssertEqual(try read("2026/a/file"), "new")
        XCTAssertEqual(try read("2026/b/file"), "old")
        XCTAssertEqual(try read("2026/extra"), "keep")
    }

    func testS3UploadAndDownloadUseNestedPrefixesAndKeepUnrelatedFiles() async throws {
        let server = try LocalS3HTTPFixture()
        defer { server.stop() }
        let client = S3Client(endpoint: S3Endpoint(base: server.base, region: "test", pathStyle: true),
                              signer: S3Signer(accessKey: "fixture", secretKey: "fixture", region: "test"))
        let fs = S3FS(client: client, currentPath: "/bucket")
        try server.seed("dir/sub/keep", Data("keep".utf8))
        try server.seed("dir/sub/file", Data("remote".utf8))
        try write(src, "dir/sub/file", "local")
        try write(src, "dir/sub/added", "add")
        let items = try await LocalFS().listDirectory(src.path)
        let upload = try await TransferPlan(items: items, destination: "/bucket")
            .resolvingCopies(from: LocalFS(), to: .remote(fs)) {
                XCTAssertEqual($0.relativePath, "dir/sub/file")
                return .skipAll
            }
        await run(upload, using: S3TransferProvider(client: client, downloading: false))
        XCTAssertEqual(try server.objects()["dir/sub/added"], Data("add".utf8))
        XCTAssertEqual(try server.objects()["dir/sub/file"], Data("remote".utf8))
        try write(dst, "dir/sub/added", "old")
        try write(dst, "dir/sub/file.part", "unrelated")
        let remote = try await fs.listDirectory("/bucket")
        let download = try await TransferPlan(items: remote, destination: dst.path)
            .resolvingCopies(from: fs, to: .local) { _ in .overwriteAll }
        await run(download, using: S3TransferProvider(client: client, downloading: true))
        XCTAssertEqual(try read("dir/sub/added"), "add")
        XCTAssertEqual(try read("dir/sub/file"), "remote")
        XCTAssertEqual(try read("dir/sub/file.part"), "unrelated")
        XCTAssertEqual(try read("dir/sub/keep"), "keep")
    }

    func testPluginUploadAndDownloadMergeRenamedRoot() async throws {
        let session = PluginKitTests.FakeSession()
        let drive = PluginDriveSession(driveID: "plugin://test/fs", pluginID: "test", symbol: "s", session: session)
        let fs = PluginFS(drive: drive, currentPath: "/")
        try write(src, "original/b.txt", "new")
        try write(src, "original/a.txt", "add")
        let upload = try await TransferPlan(items: LocalFS().listDirectory(src.path), destination: "/", renameTo: "dir")
            .resolvingCopies(from: LocalFS(), to: .remote(fs)) {
                XCTAssertEqual($0.relativePath, "dir/b.txt")
                return .skip
            }
        await run(upload, using: PluginTransferProvider(drive: drive, mode: .upload))
        XCTAssertEqual(session.files["/dir/b.txt"], Data("bb".utf8))
        XCTAssertEqual(session.files["/dir/a.txt"], Data("add".utf8))
        XCTAssertNil(session.files["/dir/dir"])
        try write(dst, "renamed/a.txt", "old")
        try write(dst, "renamed/extra", "keep")
        let remote = try await fs.listDirectory("/").filter { $0.name == "dir" }
        let download = try await TransferPlan(items: remote, destination: dst.path, renameTo: "renamed")
            .resolvingCopies(from: fs, to: .local) {
                XCTAssertEqual($0.relativePath, "renamed/a.txt")
                return .overwrite
            }
        await run(download, using: PluginTransferProvider(drive: drive, mode: .download))
        XCTAssertEqual(try read("renamed/a.txt"), "add")
        XCTAssertEqual(try read("renamed/b.txt"), "bb")
        XCTAssertEqual(try read("renamed/extra"), "keep")
    }
}

extension CopyMergeTests {
    private func localJob(move: Bool = false) async throws -> TransferJob {
        let provider: TransferProvider = move ? LocalMoveProvider() : LocalCopyProvider(srcFS: LocalFS(), archiveRoot: false)
        return TransferJob(input: try await input(), source: LocalFS(), destination: .local,
                           provider: provider, move: move, deleteAfterCopy: nil)
    }

    private func finish(_ op: FileOperation, failures: Int = 0) async {
        let done = expectation(description: "Transfer completed")
        op.onComplete = { done.fulfill() }
        op.start()
        await fulfillment(of: [done], timeout: 10)
        XCTAssertTrue(op.isComplete)
        XCTAssertNil(op.activePhase)
        XCTAssertEqual(op.failures.count, failures, "\(op.failures)")
    }

    private func sourceExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: src.appendingPathComponent(path).path)
    }

    func testUncontestedFilesArriveBeforePromptAndCancelKeepsCompletedWork() async throws {
        try write(src, "2026/04/new", "added")
        try write(src, "2026/one", "first")
        try write(dst, "2026/one", "old")
        try write(src, "2026/04/two", "second")
        try write(dst, "2026/04/two", "old")
        var questions: [String] = []
        let job = try await localJob()
        let op = job.operation(mode: .ask) { _, conflict in
            questions.append(conflict.relativePath)
            XCTAssertEqual(try? self.read("2026/04/new"), "added")
            XCTAssertEqual(conflict.source.path, self.src.appendingPathComponent(conflict.relativePath).path)
            XCTAssertEqual(conflict.existing.path, self.dst.appendingPathComponent(conflict.relativePath).path)
            XCTAssertEqual(conflict.existing.size, 3)
            if questions.count == 1 { return .overwrite }
            XCTAssertEqual(try? self.read("2026/one"), "first")
            return .cancel
        }
        await finish(op)
        XCTAssertTrue(op.isCancelled)
        XCTAssertEqual(questions, ["2026/one", "2026/04/two"])
        XCTAssertEqual(try read("2026/04/two"), "old")
    }

    func testMoveMergesAndOnlyPrunesEmptySources() async throws {
        for name in ["2026/01/file", "2026/02/file", "2026/03/file"] {
            try write(src, name, "new")
            try write(dst, name, "old")
        }
        try write(dst, "2026/01/stay", "keep")
        try write(src, "2026/02/added", "add")
        let job = try await localJob(move: true)
        let op = job.operation(mode: .ask) { _, conflict in
            conflict.relativePath == "2026/02/file" ? .skip : .overwrite
        }
        await finish(op)
        XCTAssertFalse(sourceExists("2026/01"))
        XCTAssertFalse(sourceExists("2026/03"))
        XCTAssertTrue(sourceExists("2026/02/file"))
        XCTAssertFalse(sourceExists("2026/02/added"))
        XCTAssertEqual(try read("2026/01/stay"), "keep")
        XCTAssertEqual(try read("2026/01/file"), "new")
        XCTAssertEqual(try read("2026/02/file"), "old")
        XCTAssertEqual(try read("2026/02/added"), "add")
    }

    func testMoveRefusesDirectoryThatAppearsAfterScan() async throws {
        try write(src, "dir/file", "new")
        let plan = try await input().resolvingCopies(from: LocalFS(), to: .local) { _ in .cancel }
        try write(dst, "dir/stay", "keep")
        await run(plan, using: LocalMoveProvider(), failures: 1)
        XCTAssertTrue(sourceExists("dir/file"))
        XCTAssertEqual(try read("dir/stay"), "keep")
    }

    func testMoveRejectsFolderAliasPointingBackAtSource() async throws {
        try write(src, "2026/inner/file", "new")
        let alias = dst.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: src.appendingPathComponent("2026/inner"))
        let items = try await LocalFS().listDirectory(src.path)
        let job = TransferJob(input: TransferPlan(items: items, destination: alias.path), source: LocalFS(),
                              destination: .local, provider: LocalMoveProvider(), move: true, deleteAfterCopy: nil)
        await finish(job.operation(mode: .overwrite) { _, _ in .cancel }, failures: 1)
        XCTAssertTrue(sourceExists("2026/inner/file"))
    }

    func testAutoRenameReservesExistingAndPlannedNamesPerDirectory() async throws {
        for name in ["a/report.txt", "b/report.txt", ".hidden"] {
            try write(src, name, "new")
            try write(dst, name, "old")
        }
        try write(src, "a/report (2).txt", "planned")
        try write(dst, "a/report (3).txt", "taken")
        let job = try await localJob(move: true)
        await finish(job.operation(mode: .rename) { _, _ in XCTFail(); return .cancel })
        XCTAssertEqual(try read("a/report.txt"), "old")
        XCTAssertEqual(try read("a/report (2).txt"), "planned")
        XCTAssertEqual(try read("a/report (3).txt"), "taken")
        XCTAssertEqual(try read("a/report (4).txt"), "new")
        XCTAssertEqual(try read("b/report (2).txt"), "new")
        XCTAssertEqual(try read(".hidden (2)"), "new")
        XCTAssertFalse(sourceExists("a"))
    }

    func testConditionalPoliciesAreStrictAndCanBeAppliedAtPrompt() async throws {
        let earlier = Date(timeIntervalSince1970: 1000), later = earlier.addingTimeInterval(20)
        for mode in [TransferConflictMode.newer, .larger, .smaller] {
            let folder = mode.rawValue
            for (file, a, b) in [("one", "longer", "old"), ("two", "x", "old"), ("three", "new", "old")] {
                let name = folder + "/" + file
                try write(src, name, a)
                try write(dst, name, b)
                try FileManager.default.setAttributes([.modificationDate: file == "one" ? later : earlier],
                                                      ofItemAtPath: src.appendingPathComponent(name).path)
                try FileManager.default.setAttributes([.modificationDate: file == "two" ? later : earlier],
                                                      ofItemAtPath: dst.appendingPathComponent(name).path)
            }
            let items = try await LocalFS().listDirectory(src.path).filter { $0.name == folder }
            var calls = 0
            let plan = try await TransferPlan(items: items, destination: dst.path)
                .resolvingCopies(from: LocalFS(), to: .local) { _ in calls += 1; return .apply(mode) }
            XCTAssertEqual(calls, 1)
            await run(plan)
            XCTAssertEqual(try read(folder + "/one"), mode == .smaller ? "old" : "longer")
            XCTAssertEqual(try read(folder + "/two"), mode == .smaller ? "x" : "old")
            XCTAssertEqual(try read(folder + "/three"), "old")
        }
    }

    func testCrossBackendMoveOnlyDeletesSuccessfullyTransferredLeaves() async throws {
        let session = PluginKitTests.FakeSession()
        let drive = PluginDriveSession(driveID: "plugin://test/fs", pluginID: "test", symbol: "s", session: session)
        let fs = PluginFS(drive: drive, currentPath: "/")
        try write(src, "dir/b.txt", "new")
        try write(src, "dir/nested/new", "added")
        let job = TransferJob(input: TransferPlan(items: try await LocalFS().listDirectory(src.path), destination: "/"),
                              source: LocalFS(), destination: .remote(fs),
                              provider: PluginTransferProvider(drive: drive, mode: .upload),
                              move: true, deleteAfterCopy: DeleteProvider(sftp: nil, remoteFS: nil, permanent: true))
        let op = job.operation(mode: .ask) { _, _ in
            XCTAssertEqual(session.files["/dir/nested/new"], Data("added".utf8))
            XCTAssertTrue(self.sourceExists("dir/nested/new"))
            do { try self.write(self.src, "dir/nested/late", "added after scan") } catch { XCTFail("\(error)") }
            return .skipAll
        }
        await finish(op)
        XCTAssertFalse(sourceExists("dir/nested/new"))
        XCTAssertTrue(sourceExists("dir/nested/late"))
        XCTAssertTrue(sourceExists("dir/b.txt"))
        XCTAssertEqual(session.files["/dir/b.txt"], Data("bb".utf8))
    }

    func testCrossBackendMoveCancelledAtPromptKeepsAllOriginals() async throws {
        try write(src, "dir/added", "new")
        try write(src, "dir/conflict", "new")
        try write(dst, "dir/conflict", "old")
        let job = TransferJob(input: try await input(), source: LocalFS(), destination: .local,
                              provider: LocalCopyProvider(srcFS: LocalFS(), archiveRoot: false),
                              move: true, deleteAfterCopy: DeleteProvider(sftp: nil, remoteFS: nil, permanent: true))
        let op = job.operation(mode: .ask) { _, _ in .cancel }
        await finish(op)
        XCTAssertTrue(op.isCancelled)
        XCTAssertTrue(sourceExists("dir/added"))
        XCTAssertTrue(sourceExists("dir/conflict"))
        XCTAssertEqual(try read("dir/added"), "new")
        XCTAssertEqual(try read("dir/conflict"), "old")
    }

    func testCrossBackendMoveDoesNotRemoveEditedSource() async throws {
        try write(src, "dir/added", "new")
        try write(src, "dir/conflict", "new")
        try write(dst, "dir/conflict", "old")
        let job = TransferJob(input: try await input(), source: LocalFS(), destination: .local,
                              provider: LocalCopyProvider(srcFS: LocalFS(), archiveRoot: false),
                              move: true, deleteAfterCopy: DeleteProvider(sftp: nil, remoteFS: nil, permanent: true))
        let op = job.operation(mode: .ask) { _, _ in
            do { try self.write(self.src, "dir/added", "edited") } catch { XCTFail("\(error)") }
            return .skip
        }
        await finish(op, failures: 1)
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("dir/added"), encoding: .utf8), "edited")
        XCTAssertEqual(try read("dir/added"), "new")
    }

    func testQueueDoesNotAdvanceBetweenTransferPhases() async throws {
        try write(src, "new", "added")
        try write(src, "conflict", "replace")
        try write(dst, "conflict", "old")
        let queue = TransferQueue()
        var events: [String] = []
        let first = try await localJob().operation(mode: .ask) { op, _ in
            XCTAssertTrue(queue.current === op)
            XCTAssertEqual(try? self.read("new"), "added")
            events.append("prompt")
            return .overwrite
        }
        let second = FileOperation(type: .copy, sources: ["second"])
        second.perItemOperation = { _ in
            XCTAssertEqual(try self.read("conflict"), "replace")
            events.append("second")
        }
        let done = expectation(description: "Queue drained")
        queue.enqueue(first) { events.append("first finished") }
        queue.enqueue(second) { done.fulfill() }
        await fulfillment(of: [done], timeout: 10)
        XCTAssertEqual(events, ["prompt", "first finished", "second"])
        XCTAssertFalse(queue.isActive)
    }

    func testDefaultModeRequiresExplicitSaveAndGeneralResetClearsIt() throws {
        let name = "net.qian.double-finder.tests." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        XCTAssertEqual(TransferConflictMode.preferred(in: prefs), .ask)
        prefs.set("invalid", forKey: TransferConflictMode.defaultsKey)
        XCTAssertEqual(TransferConflictMode.preferred(in: prefs), .ask)
        prefs.set("rename", forKey: TransferConflictMode.defaultsKey)
        XCTAssertEqual(TransferConflictMode.preferred(in: prefs), .rename)
        SettingsReset.reset(category: "general", in: prefs)
        XCTAssertEqual(TransferConflictMode.preferred(in: prefs), .ask)
    }
}

extension CopyMergeTests {
    func testSizeRuleRefreshesStalePanelMetadata() async throws {
        try write(src, "file", "x")
        try write(dst, "file", "old")
        let job = try await localJob()
        try write(src, "file", "longer after queueing")
        await finish(job.operation(mode: .larger) { _, _ in XCTFail(); return .cancel })
        XCTAssertEqual(try read("file"), "longer after queueing")
    }

    func testFailedPluginDownloadPreservesExistingFile() async throws {
        let session = PluginKitTests.FakeSession()
        try write(dst, "missing.txt", "old")
        do {
            try await PluginFS.downloadTree(session, path: "/missing.txt", isDirectory: false,
                                            toLocalDirectory: dst.path, progress: { _ in })
            XCTFail("Download of missing file succeeded")
        } catch {
            XCTAssertEqual(try read("missing.txt"), "old")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dst.path), ["missing.txt"])
        }
    }

    func testCancellingQueueAtPromptDoesNotExecuteChoice() async throws {
        try write(src, "dir/new", "added")
        try write(src, "dir/conflict", "new")
        try write(dst, "dir/conflict", "old")
        let queue = TransferQueue()
        let job = try await localJob(move: true)
        let op = job.operation(mode: .ask) { _, _ in
            queue.cancelCurrent()
            return .overwrite
        }
        let done = expectation(description: "Cancelled queue")
        queue.enqueue(op) { done.fulfill() }
        await fulfillment(of: [done], timeout: 10)
        XCTAssertTrue(op.isCancelled)
        XCTAssertEqual(try read("dir/conflict"), "old")
        XCTAssertTrue(sourceExists("dir/conflict"))
        XCTAssertEqual(try read("dir/new"), "added")
        XCTAssertFalse(sourceExists("dir/new"))
    }
}
