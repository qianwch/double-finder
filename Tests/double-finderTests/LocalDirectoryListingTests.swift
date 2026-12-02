import XCTest
@testable import double_finder

final class LocalDirectoryListingTests: XCTestCase {
    func testDirectorySymlinksUseTargetTypeAndKeepLinkMetadata() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("df-local-links-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("actual folder 中文")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("target bytes".utf8).write(to: target.appendingPathComponent("child.txt"))
        let targets = ["skills": "actual folder 中文", "sessions": target.path, ".hidden": "skills", "chain": "skills"]
        for (name, destination) in targets {
            try fm.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: destination)
        }
        let fs = LocalFS()
        let items = try await fs.listDirectory(root.path)
        for name in targets.keys {
            let item = try XCTUnwrap(items.first { $0.name == name })
            XCTAssertTrue(item.isDirectory, name)
            XCTAssertTrue(item.isSymlink, name)
            let listedURL = URL(fileURLWithPath: item.path)
            XCTAssertEqual(listedURL.lastPathComponent, name)
            // Foundation may normalize /var to /private/var while enumerating.
            // Resolve the parent only, so this still rejects a target path.
            XCTAssertEqual(listedURL.deletingLastPathComponent().resolvingSymlinksInPath().path,
                           root.resolvingSymlinksInPath().path)
            XCTAssertEqual(item.kind, "Folder")
            XCTAssertEqual(item.formattedSize, "<DIR>")
            let attrs = try fm.attributesOfItem(atPath: item.path)
            XCTAssertEqual(item.size, (attrs[.size] as? NSNumber)?.int64Value, "Keep the link's size, not its target's")
        }
        XCTAssertTrue(try XCTUnwrap(items.first { $0.name == ".hidden" }).isHidden)
        let children = try await fs.listDirectory(root.appendingPathComponent("chain").path)
        XCTAssertEqual(children.map(\.name), ["child.txt"])
        XCTAssertEqual(children.first?.path, root.appendingPathComponent("chain/child.txt").path)
    }

    func testFileLinksBrokenLinksAndLoopsAreNotDirectories() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("df-local-links-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("file".utf8).write(to: root.appendingPathComponent("file.txt"))
        let targets = ["file link": "file.txt", "broken": "missing/", "loop": "loop", "loop-a": "loop-b", "loop-b": "loop-a"]
        for (name, destination) in targets {
            try fm.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: destination)
        }
        let items = try await LocalFS().listDirectory(root.path)
        XCTAssertEqual(items.count, targets.count + 1, "Dangling links must remain visible")
        for name in targets.keys {
            let item = try XCTUnwrap(items.first { $0.name == name })
            XCTAssertFalse(item.isDirectory, name)
            XCTAssertTrue(item.isSymlink, name)
            XCTAssertEqual(item.kind, "Alias")
        }
        let file = try XCTUnwrap(items.first { $0.name == "file.txt" })
        XCTAssertFalse(file.isDirectory)
        XCTAssertFalse(file.isSymlink)
    }

    func testNestedNavigationKeepsDirectoryLinkPath() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("df-local-links-" + UUID().uuidString)
        try fm.createDirectory(at: root.appendingPathComponent("target/subdir/deeper"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("alias").path, withDestinationPath: "target")
        let fs = LocalFS()
        let first = try await fs.listDirectory(root.appendingPathComponent("alias").path + "/")
        let subdir = try XCTUnwrap(first.first)
        XCTAssertTrue(subdir.isDirectory)
        XCTAssertEqual(subdir.path, root.appendingPathComponent("alias/subdir").path)
        let second = try await fs.listDirectory(subdir.path)
        XCTAssertEqual(second.first?.path, root.appendingPathComponent("alias/subdir/deeper").path)
        XCTAssertTrue(try XCTUnwrap(second.first).isDirectory)
    }
}
