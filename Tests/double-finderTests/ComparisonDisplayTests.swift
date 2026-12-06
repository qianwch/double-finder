import AppKit
import XCTest
@testable import double_finder

final class ComparisonDisplayTests: XCTestCase {
    func testSyntaxUsesSourceLinesAcrossMultilineComments() throws {
        let text = FileComparison.Text(lines: ["/* start", "", "🐱 中文 */ let x = 42", "let y = \"text\""], fileExtension: "SWIFT")
        let tokens = text.tokens(at: 2)
        let source = text.lines[2] as NSString
        XCTAssertEqual(tokens.map { source.substring(with: $0.range) }, ["🐱 中文 */", "let", "42"])
        XCTAssertEqual(tokens.map(\.kind), [.comment, .keyword, .number])
        XCTAssertEqual(text.tokens(at: 3).map(\.kind), [.keyword, .string])
        XCTAssertTrue(FileComparison.Text(lines: ["let x = 42"], fileExtension: "txt").tokens(at: 0).isEmpty)
    }

    func testEachSideUsesItsOwnGrammarAndQuotedCommentMarkersStayInStrings() {
        let lines = ["let s = \"/*\"", "# comment", "return 1"]
        let python = FileComparison.Text(lines: lines, fileExtension: "py")
        let js = FileComparison.Text(lines: lines, fileExtension: "js")
        XCTAssertEqual(python.tokens(at: 1).map(\.kind), [.comment])
        XCTAssertTrue(js.tokens(at: 1).isEmpty)
        XCTAssertEqual(js.tokens(at: 2).map(\.kind), [.keyword, .number])
    }

    func testStructuredFormatsHighlightTheirOwnSyntax() {
        func tokens(_ line: String, _ ext: String) -> [String] {
            FileComparison.Text(lines: [line], fileExtension: ext).tokens(at: 0)
                .filter { $0.kind == .keyword }.map { (line as NSString).substring(with: $0.range) }
        }
        XCTAssertEqual(tokens("<service>text</service>", "xml"), ["service", "service"])
        XCTAssertEqual(tokens(#"{"key": "value"}"#, "json"), [#""key""#])
        XCTAssertEqual(tokens(".card { font-size: 12px; }", "css"), ["font-size"])
        XCTAssertEqual(tokens("Select name From users", "sql"), ["Select", "From"])
    }

    @MainActor func testSyntaxSwitchRetainsInlineDifferenceAndUsesPhysicalSide() throws {
        _ = NSApplication.shared
        let left = FileComparison.Text(lines: ["let rate = 10"], fileExtension: "swift")
        let right = FileComparison.Text(lines: ["let rate = 20"], fileExtension: "txt")
        let controller = CompareFilesWindow(left: .init(path: "/a.swift", text: left),
                                            right: .init(path: "/b.txt", text: right),
                                            rows: [.changed(left: 1, right: 1)])
        let root = try XCTUnwrap(controller.window?.contentView)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(root)
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        let toggle = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == tr("Syntax highlighting") })
        func cell(_ column: Int) throws -> NSAttributedString {
            let view = controller.tableView(table, viewFor: table.tableColumns[column], row: 0)
            return try XCTUnwrap((view as? NSTextField)?.attributedStringValue)
        }
        let before = try cell(1), plain = try cell(3)
        let change = (before.string as NSString).range(of: "10").location
        XCTAssertNotEqual(before.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .labelColor)
        XCTAssertEqual(plain.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .labelColor)
        XCTAssertNotNil(before.attribute(.backgroundColor, at: change, effectiveRange: nil))
        toggle.performClick(nil)
        let after = try cell(1)
        XCTAssertEqual(after.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .labelColor)
        XCTAssertNotNil(after.attribute(.backgroundColor, at: change, effectiveRange: nil))
    }

    func testContextMergesNearbySectionsAndRetainsSourcePositions() {
        let rows = (0..<30).map { i -> DiffEngine.Row in
            [1, 6, 22].contains(i) ? .changed(left: i + 1, right: i + 1) : .same(left: i + 1, right: i + 1)
        }
        let index = ComparisonDisplayRows(rows)
        XCTAssertEqual(index.sectionStarts, [1, 6, 22])
        XCTAssertEqual(index.visible(in: .differences), [1, 6, 22])
        XCTAssertEqual(index.visible(in: .context), Array(0...9) + Array(19...25))
        XCTAssertEqual(index.visible(in: .all), Array(0..<30))
    }
}
