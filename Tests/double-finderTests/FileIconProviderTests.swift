import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import double_finder

/// Async integration tests for FileIconProvider.
/// These tests use real temp files (not mocks) and XCTestExpectation so they
/// are deterministic and don't rely on sleep.
final class FileIconProviderTests: XCTestCase {

    var tempURL: URL!
    var tempPath: String { tempURL.path }

    override func setUp() async throws {
        try await super.setUp()
        // Create a real temp file so NSWorkspace can resolve its icon.
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("FileIconProviderTests_\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: url.path, contents: Data("hello".utf8))
        tempURL = url
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempURL)
        try await super.tearDown()
    }

    private func makeItem() -> FileItem {
        FileItem(
            id: UUID(),
            name: tempURL.lastPathComponent,
            path: tempPath,
            isDirectory: false,
            isArchive: false,
            size: 5,
            modified: Date(),
            isHidden: false,
            isSymlink: false,
            permissions: "rw-r--r--"
        )
    }

    func testThumbnailResizePreservesAspectRatio() async throws {
        try await MainActor.run {
            for size in [NSSize(width: 120, height: 60), NSSize(width: 60, height: 120)] {
                let source = NSImage(size: size)
                source.lockFocus()
                NSColor.red.setFill()
                NSRect(origin: .zero, size: size).fill()
                source.unlockFocus()
                let result = fileIconResized(source, to: 48, preserveAspectRatio: true)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(result.tiffRepresentation)))
                let center = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2))
                XCTAssertGreaterThan(center.alphaComponent, 0.9)
                let margin = size.width > size.height
                    ? bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 1)
                    : bitmap.colorAt(x: 1, y: bitmap.pixelsHigh / 2)
                XCTAssertLessThan(try XCTUnwrap(margin).alphaComponent, 0.1,
                                  "Non-square thumbnails must have transparent margins, not stretch")
            }
        }
    }

    // MARK: - Test 1: icon(for:) returns a non-nil placeholder immediately

    func testIconForUncachedFileReturnsImmediately() async throws {
        let provider = await MainActor.run { FileIconProvider() }
        let item = makeItem()
        let side: CGFloat = 16

        // icon() must return synchronously (non-nil placeholder) without blocking.
        let image = await MainActor.run {
            provider.icon(for: item, side: side, wantThumbnail: false)
        }
        // Must be non-nil
        XCTAssertNotNil(image)
        XCTAssertEqual(image.size.width, side)
        XCTAssertEqual(image.size.height, side)
    }

    // MARK: - Test 2: onReady fires after async resolution, then cache hit

    func testOnReadyFiresAndCacheIsPopulated() async throws {
        let provider = await MainActor.run { FileIconProvider() }
        let item = makeItem()
        let side: CGFloat = 16

        let expectation = XCTestExpectation(description: "onReady fires for our path")

        await MainActor.run {
            provider.onReady = { path in
                if path == item.path {
                    expectation.fulfill()
                }
            }
            // Request the icon to enqueue async resolution
            _ = provider.icon(for: item, side: side, wantThumbnail: false)
        }

        await fulfillment(of: [expectation], timeout: 5.0)

        // After onReady fires, the cache should have the resolved icon.
        let cachedImage = await MainActor.run {
            provider.icon(for: item, side: side, wantThumbnail: false)
        }
        XCTAssertNotNil(cachedImage)
    }

    // MARK: - Test 3: clear() empties the cache — next request enqueues and fires onReady again

    func testClearEmptiesCacheAndOnReadyFiresAgain() async throws {
        let provider = await MainActor.run { FileIconProvider() }
        let item = makeItem()
        let side: CGFloat = 16

        // Phase 1: let it resolve once.
        let expectation1 = XCTestExpectation(description: "onReady fires (first time)")
        await MainActor.run {
            provider.onReady = { path in
                if path == item.path { expectation1.fulfill() }
            }
            _ = provider.icon(for: item, side: side, wantThumbnail: false)
        }
        await fulfillment(of: [expectation1], timeout: 5.0)

        // Phase 2: clear and request again — should enqueue and fire onReady again.
        let expectation2 = XCTestExpectation(description: "onReady fires (after clear)")
        await MainActor.run {
            provider.clear()
            provider.onReady = { path in
                if path == item.path { expectation2.fulfill() }
            }
            // After clear, this call should treat the path as uncached (return placeholder)
            // and enqueue a new resolution.
            let img = provider.icon(for: item, side: side, wantThumbnail: false)
            XCTAssertNotNil(img)  // placeholder still returned immediately
        }
        await fulfillment(of: [expectation2], timeout: 5.0)
    }

    // MARK: - Test 4: same-extension files share one cached icon bitmap

    func testSameExtensionSharesCachedIcon() async throws {
        let provider = await MainActor.run { FileIconProvider() }
        let itemA = makeItem()
        let side: CGFloat = 16

        // Resolve A's icon.
        let ready = XCTestExpectation(description: "onReady for A")
        await MainActor.run {
            provider.onReady = { _ in ready.fulfill() }
            _ = provider.icon(for: itemA, side: side, wantThumbnail: false)
        }
        await fulfillment(of: [ready], timeout: 5.0)

        // A different .txt file that was NEVER requested must hit the same
        // extension-keyed cache entry (identical NSImage instance) — this is
        // what keeps a 100k-file directory at a handful of icon resolutions
        // instead of one per file.
        let itemB = FileItem(
            id: UUID(), name: "other.txt", path: "/nonexistent/other.txt",
            isDirectory: false, isArchive: false, size: 0, modified: Date(),
            isHidden: false, isSymlink: false, permissions: "")
        let (a, b) = await MainActor.run {
            (provider.icon(for: itemA, side: side, wantThumbnail: false),
             provider.icon(for: itemB, side: side, wantThumbnail: false))
        }
        XCTAssertTrue(a === b, "same-extension files must share one cached bitmap")
    }

    // MARK: - Test 5: cancelOffscreen drops pending requests

    /// A link must remain visibly distinct even when its type icon is shared
    /// with an ordinary entry, including before asynchronous loading finishes.
    func testSymlinksRemainDistinctFromOrdinaryEntries() async throws {
        for (directory, thumbnail) in [(true, false), (false, false), (false, true)] {
            let provider = await MainActor.run { FileIconProvider() }
            let root = "/double-finder-nonlocal-\(UUID().uuidString)"
            let ordinary = FileItem(
                id: UUID(), name: "ordinary.txt", path: "\(root)/ordinary.txt",
                isDirectory: directory, isArchive: false, size: 0, modified: Date(),
                isHidden: false, isSymlink: false, permissions: "")
            let link = FileItem(
                id: UUID(), name: "link.txt", path: "\(root)/link.txt",
                isDirectory: directory, isArchive: false, size: 0, modified: Date(),
                isHidden: false, isSymlink: true, permissions: "")
            let ready = XCTestExpectation(description: "Both ordinary and link icons resolved")
            ready.expectedFulfillmentCount = 2
            await MainActor.run {
                provider.onReady = { _ in ready.fulfill() }
                let plain = provider.icon(for: ordinary, side: 16, wantThumbnail: thumbnail)
                let badged = provider.icon(for: link, side: 16, wantThumbnail: thumbnail)
                XCTAssertNotEqual(plain.tiffRepresentation, badged.tiffRepresentation,
                                  "Link placeholders must already carry a visible badge")
            }
            await fulfillment(of: [ready], timeout: 5)
            await MainActor.run {
                let plain = provider.icon(for: ordinary, side: 16, wantThumbnail: thumbnail)
                let badged = provider.icon(for: link, side: 16, wantThumbnail: thumbnail)
                XCTAssertNotEqual(plain.tiffRepresentation, badged.tiffRepresentation,
                                  "A shared type icon must not erase the link badge")
                provider.retainCached(paths: [ordinary.path, link.path])
                XCTAssertTrue(badged === provider.icon(for: link, side: 16, wantThumbnail: thumbnail))
                XCTAssertTrue(plain === provider.icon(for: ordinary, side: 16, wantThumbnail: thumbnail))
            }
        }
    }

    /// Remote/archived files have no local path, but must still use their
    /// registered file-type icon rather than caching the generic paper icon.
    func testNonlocalFilesUseFileTypeIcons() async throws {
        for ext in ["xlsx", "PPTX", "docx", "pdf"] {
            for thumbnail in [false, true] {
                let item = FileItem(
                    id: UUID(), name: "report.\(ext)",
                    path: "/double-finder-nonlocal-\(UUID().uuidString)/report.\(ext)",
                    isDirectory: false, isArchive: false, size: 0, modified: Date(),
                    isHidden: false, isSymlink: false, permissions: "")
                XCTAssertFalse(FileManager.default.fileExists(atPath: item.path))
                let provider = await MainActor.run { FileIconProvider() }
                let ready = XCTestExpectation(description: "Resolved nonlocal \(ext), thumbnail=\(thumbnail)")
                await MainActor.run {
                    provider.onReady = { _ in ready.fulfill() }
                    _ = provider.icon(for: item, side: 32, wantThumbnail: thumbnail)
                }
                await fulfillment(of: [ready], timeout: 5)
                try await MainActor.run {
                    let type = try XCTUnwrap(UTType(filenameExtension: ext.lowercased()))
                    let expected = fileIconResized(NSWorkspace.shared.icon(for: type), to: 32,
                                                   preserveAspectRatio: thumbnail)
                    let actual = provider.icon(for: item, side: 32, wantThumbnail: thumbnail)
                    XCTAssertEqual(actual.tiffRepresentation, expected.tiffRepresentation,
                                   "Nonlocal .\(ext) must show its file-type icon (thumbnail=\(thumbnail))")
                }
            }
        }
    }

    func testCancelOffscreenDropsPendingRequests() async throws {
        let provider = await MainActor.run { FileIconProvider() }
        let item = makeItem()
        let side: CGFloat = 16

        // Enqueue then immediately cancel (not in keepPaths).
        // We won't assert onReady fires — we only verify this doesn't crash/hang.
        await MainActor.run {
            _ = provider.icon(for: item, side: side, wantThumbnail: false)
            provider.cancelOffscreen(keepPaths: [])
        }
        // Give a moment to ensure no crash from a cancelled-then-resumed operation.
        try await Task.sleep(nanoseconds: 200_000_000)
    }
}
