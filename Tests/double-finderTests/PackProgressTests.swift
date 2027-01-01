import XCTest
@testable import double_finder

/// Archive contents, source-byte progress and cleanup across pack formats.
final class PackProgressTests: XCTestCase {
    private var dir = ""

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "PackProgressTests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // Two source files with known sizes (data is incompressible-ish random).
        var bytes = [UInt8](repeating: 0, count: 100_000)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        try Data(bytes).write(to: URL(fileURLWithPath: dir + "/a.bin"))
        try Data(bytes[0..<50_000]).write(to: URL(fileURLWithPath: dir + "/b.bin"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// Collects progress deltas thread-safely (reporters run off the main thread).
    private final class Sum: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        func add(_ d: Int64) { lock.lock(); value += d; lock.unlock() }
        var total: Int64 { lock.lock(); defer { lock.unlock() }; return value }
    }

    func testPackExclusionsMatchComponentsWithoutDroppingUserFiles() {
        for path in ["Icon\r", ".fseventsd/log", "photos/.AppleDouble/a", "disk/.TemporaryItems/work",
                     "folder/desktop.INI", "folder/EhThumbs.db", ".notes.swp", "docs/~$预算.xlsx", "~DF42.TMP"] {
            XCTAssertTrue(PackExclusions.ignores(path: path), path)
        }
        for path in [".config/options", ".gitignore", "node_modules/a", ".DS_Store.bak", "__MACOSX-old/a",
                     "notes.tmp", "notes~", "Icon", "photo._preview", "budget~$final.xlsx", ".~lock.readme"] {
            XCTAssertFalse(PackExclusions.ignores(path: path), path)
        }
    }

    func testAllFormatsOmitMetadataAndOfficeLocksButKeepUserDotfiles() async throws {
        let root = URL(fileURLWithPath: dir)
        let keep = ["src/.env", "src/.git/config", "src/doc/report.docx", "src/doc/Thumbs.db.txt"]
        let skip = [".DS_Store", "src/._cover.jpg", "src/doc/THUMBS.DB", "src/doc/~$report.docx",
                    "src/doc/.~lock.report.docx#", "src/doc/~WRD1234.tmp", "src/__MACOSX/doc/report.docx",
                    "src/.Spotlight-V100/index", "src/empty/.DS_Store", "__MACOSX/selected.txt"]
        for name in keep + skip {
            let file = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        let sources = ["src", ".DS_Store", "__MACOSX/selected.txt"].map { dir + "/" + $0 }
        for format in ArchiveFormat.allCases {
            let output = dir + "/out." + format.fileExtension
            let sum = Sum()
            try await LocalFS().createArchive(sources: sources, to: output, format: format, level: 1,
                                              password: nil, baseDir: dir, progress: { sum.add($0) })
            let entries = try LibArchive.listEntries(archivePath: output, password: nil)
            XCTAssertEqual(Set(entries.filter { !$0.isDir }.map(\.path)), Set(keep), format.rawValue)
            XCTAssertEqual(Set(entries.filter(\.isDir).map(\.path)), ["src", "src/.git", "src/doc", "src/empty"], format.rawValue)
            XCTAssertEqual(sum.total, Int64(keep.count), format.rawValue)
        }
    }

    func testIgnoredSelectionDoesNotOverwriteAnArchiveOrItsVolumes() async throws {
        let ignored = dir + "/~$budget.xlsx"
        try Data([1]).write(to: URL(fileURLWithPath: ignored))
        for split in [false, true] {
            let base = dir + "/old.zip"
            let output = URL(fileURLWithPath: split ? base + ".001" : base)
            try Data("keep".utf8).write(to: output)
            try await LocalFS().createArchive(sources: [ignored], to: base, format: .zip, level: 0,
                                              password: nil, volumeSize: split ? 1024 : nil)
            XCTAssertEqual(try Data(contentsOf: output), Data("keep".utf8))
        }
    }

    func testLibArchiveCreateReportsAllSourceBytes() throws {
        let out = dir + "/out.zip"
        let sum = Sum()
        try LibArchive.create(sources: [(dir + "/a.bin", "a.bin"), (dir + "/b.bin", "b.bin")],
                              to: out, format: .zip, level: 5, password: nil,
                              onBytes: { sum.add($0) })
        XCTAssertEqual(sum.total, 150_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out))
    }

    func testLibArchiveCreateCancels() {
        let out = dir + "/out.zip"
        XCTAssertThrowsError(
            try LibArchive.create(sources: [(dir + "/a.bin", "a.bin")],
                                  to: out, format: .zip, level: 5, password: nil,
                                  shouldCancel: { true })
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testSevenZipEngineReportsFullTotal() async throws {
        let out = dir + "/out.7z"
        let sum = Sum()
        // .sevenZip goes to the in-process 7-Zip engine; its cumulative byte
        // counter is turned into the deltas the progress bar consumes.
        try await LocalFS().createArchive(sources: [dir + "/a.bin", dir + "/b.bin"], to: out,
                                          format: .sevenZip, level: 5, password: nil,
                                          totalSourceBytes: 150_000,
                                          progress: { sum.add($0) })
        XCTAssertEqual(sum.total, 150_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out))
    }

    func testRemovePackOutputsSplit() throws {
        let base = dir + "/x.7z"
        for ext in ["001", "002", "010"] {
            FileManager.default.createFile(atPath: base + "." + ext, contents: Data([1]))
        }
        FileManager.default.createFile(atPath: dir + "/x.7z.txt", contents: Data([1]))  // not a volume
        LocalFS.removePackOutputs(archivePath: base, split: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: base + ".001"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: base + ".002"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: base + ".010"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/x.7z.txt"))
    }

    func testRemovePackOutputsSingle() throws {
        let out = dir + "/y.zip"
        FileManager.default.createFile(atPath: out, contents: Data([1]))
        LocalFS.removePackOutputs(archivePath: out, split: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out))
    }
}
