import XCTest
@testable import double_finder

final class FileComparisonTests: XCTestCase {
    private func item(_ path: String) -> FileItem {
        FileItem(id: UUID(), name: (path as NSString).lastPathComponent, path: path,
                 isDirectory: false, isArchive: false, size: 0, modified: Date(),
                 isHidden: false, isSymlink: false, permissions: "")
    }

    func testOppositeSelectionWinsOverSameNameWithEitherPanelActive() throws {
        let left = item("/left/name.txt"), right = item("/right/chosen.txt")
        for active in [PanelSide.left, .right] {
            let pair = try XCTUnwrap(FileComparison.pair(left: [left], right: [right], active: active) {
                XCTFail("Both files are selected")
                return nil
            })
            XCTAssertEqual(pair.0.item, left)
            XCTAssertEqual(pair.1.item, right)
            XCTAssertEqual(pair.0.side, .left)
            XCTAssertEqual(pair.1.side, .right)
        }
    }

    func testTwoMarkedInActivePanelAndFallbackForEmptyOppositePanel() throws {
        let a = item("/right/one"), b = item("/right/two"), fallback = item("/left/one")
        let marked = try XCTUnwrap(FileComparison.pair(left: [], right: [a, b], active: .right) { nil })
        XCTAssertEqual([marked.0.item, marked.1.item], [a, b])
        XCTAssertEqual(marked.0.side, .right)
        let pair = try XCTUnwrap(FileComparison.pair(left: [], right: [a], active: .right) { fallback })
        XCTAssertEqual([pair.0.item, pair.1.item], [fallback, a])
        XCTAssertNil(FileComparison.pair(left: [.parentEntry(for: "/")], right: [], active: .left) { nil })
    }

    private func compare(_ a: Data, _ b: Data, ext: String = "txt", limit: Int = 32 << 20) throws -> FileComparison.Result {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let left = dir.appendingPathComponent("left." + ext), right = dir.appendingPathComponent("right." + ext)
        try a.write(to: left)
        try b.write(to: right)
        return try FileComparison.read(left: left, right: right, textLimit: limit)
    }

    func testUTF16BOMAndUTF8WithCRLFAlignAsText() throws {
        let a = Data([0xff, 0xfe]) + "第一行\r\nold\r\n".data(using: .utf16LittleEndian)!
        let b = Data("第一行\nnew\n".utf8)
        guard case let .text(left, right, rows) = try compare(a, b) else { return XCTFail("Expected text") }
        XCTAssertEqual(left.lines.first, "第一行")
        XCTAssertEqual(right.lines.first, left.lines.first)
        XCTAssertEqual(rows.filter(\.isDifference), [.changed(left: 2, right: 2)])
    }

    func testBinaryChecksTailAndLengthBeyondTextLimit() throws {
        var data = Data(repeating: 0x41, count: (1 << 20) + 200)
        data[0] = 0
        guard case .bytes(identical: true, limitedText: false) = try compare(data, data, limit: 10) else { return XCTFail() }
        var other = data
        other[other.count - 1] = 66
        guard case .bytes(identical: false, limitedText: false) = try compare(data, other, limit: 10) else { return XCTFail() }
        guard case .bytes(identical: false, limitedText: false) = try compare(data, data.dropLast(), limit: 10) else { return XCTFail() }
    }

    func testLargeTextGetsExplicitByteResultAndFinalNewlineIsVisible() throws {
        guard case .bytes(identical: false, limitedText: true) = try compare(Data("first".utf8), Data("other".utf8), limit: 3) else { return XCTFail() }
        guard case let .text(_, _, rows) = try compare(Data("text".utf8), Data("text\n".utf8)) else { return XCTFail() }
        XCTAssertTrue(rows.contains(where: \.isDifference))
    }

    func testBOMlessUTF16AndPrintablePDF() throws {
        let encoded = "Hello world".data(using: .utf16BigEndian)!
        guard case let .text(_, right, rows) = try compare(encoded, Data("Hello world".utf8)) else { return XCTFail() }
        XCTAssertEqual(right.lines, ["Hello world"])
        XCTAssertFalse(rows.contains(where: \.isDifference))
        guard case .bytes(identical: true, limitedText: false) = try compare(Data("%PDF-1.4".utf8), Data("%PDF-1.4".utf8)) else { return XCTFail() }
    }

    @MainActor func testSameVirtualPathOnDifferentDrivesUsesEachDrivesActualBytes() async throws {
        func input(_ bytes: String, driveID: String) -> FileComparison.Input {
            let session = RelayContentSession()
            session.files["/name.txt"] = Data(bytes.utf8)
            let drive = PluginDriveSession(driveID: driveID, pluginID: "test", symbol: "folder", session: session)
            let request = FileContentRequest(reference: .init(endpointID: .remote(driveID), path: "/name.txt"),
                                             size: Int64(bytes.utf8.count), modified: .distantPast)
            return .init(request: request, fs: PluginFS(drive: drive, currentPath: "/"))
        }
        let result = try await FileComparison.compare(left: input("old", driveID: "A"), right: input("new", driveID: "B"))
        guard case let .text(left, right, rows) = result else { return XCTFail() }
        XCTAssertEqual(left.lines, ["old"])
        XCTAssertEqual(right.lines, ["new"])
        XCTAssertEqual(rows, [.changed(left: 1, right: 1)])
    }

    func testInlineChangesKeepSeparatedEditsAndUseUTF16Ranges() {
        let changes = DiffEngine.inlineChanges(left: "🐱A中B!", right: "🐱a中b!")
        XCTAssertEqual(changes.left, [NSRange(location: 2, length: 1), NSRange(location: 4, length: 1)])
        XCTAssertEqual(changes.right, changes.left)
    }
}
