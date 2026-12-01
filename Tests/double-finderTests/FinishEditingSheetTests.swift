import XCTest
@testable import double_finder

final class FinishEditingSheetTests: XCTestCase {
    func testFinishUsesSelectedCopyAfterSheetDismissal() throws { try exercise(finish: true) }
    func testCancelDoesNotFinishAnyCopy() throws { try exercise(finish: false) }

    private func exercise(finish: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("df-finish-ui-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let main = root.appendingPathComponent("main.swift")
        try #"""
        import AppKit
        func tr(_ key: String) -> String { key }
        func tr(_ key: String, _ args: CVarArg...) -> String { String(format: key, arguments: args) }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            parent.alphaValue = ProcessInfo.processInfo.environment["DF_FINISH_SHEET_PREVIEW"] == nil ? 0 : 1
            parent.orderFront(nil)
            let entries = [
                FinishEditingSheet.Entry(localURL: URL(fileURLWithPath: "/owned/first/note.txt"), sourcePath: "/remote/a/note.txt", serverLabel: "server-a", openedAt: Date()),
                FinishEditingSheet.Entry(localURL: URL(fileURLWithPath: "/owned/second/note.txt"), sourcePath: "/remote/中文 空格/note.txt", serverLabel: "server-b", openedAt: Date())
            ]
            let sheet = FinishEditingSheet(entries: entries)
            sheet.window?.alphaValue = ProcessInfo.processInfo.environment["DF_FINISH_SHEET_PREVIEW"] == nil ? 0 : 1
            sheet.beginSheet(on: parent) { entry in
                DispatchQueue.main.async {
                    guard parent.attachedSheet == nil else { exit(72) }
                    let text = entry?.localURL.path ?? "cancelled"
                    FileHandle.standardOutput.write(Data((text + "\n").utf8))
                    exit(0)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let content = sheet.window?.contentView,
                      let picker = content.subviews.compactMap({ $0 as? NSPopUpButton }).first else { exit(73) }
                picker.selectItem(at: 1)
                app.sendAction(picker.action!, to: picker.target, from: picker)
                sheet.window?.display()
                if let path = ProcessInfo.processInfo.environment["DF_FINISH_SHEET_PREVIEW"] {
                    let capture = Process()
                    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-l\(sheet.window!.windowNumber)", path]
                    try? capture.run()
                    capture.waitUntilExit()
                }
                let title = CommandLine.arguments[1] == "finish" ? "Finish Editing" : "Cancel"
                guard let button = content.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else { exit(74) }
                button.performClick(nil)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { exit(70) }
            withExtendedLifetime(sheet) { app.run() }
        }
        """#.write(to: main, atomically: true, encoding: .utf8)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/double-finder/Utils/FinishEditingSheet.swift")
        let binary = root.appendingPathComponent("FinishEditingProbe")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["swiftc", "-swift-version", "5", source.path, main.path, "-o", binary.path]
        let errors = Pipe()
        compiler.standardError = errors
        try compiler.run()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, String(decoding: diagnostics, as: UTF8.self))
        guard compiler.terminationStatus == 0 else { return }
        let process = Process()
        process.executableURL = binary
        process.arguments = [finish ? "finish" : "cancel"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let events = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(decoding: events, as: UTF8.self), finish ? "/owned/second/note.txt\n" : "cancelled\n")
    }
}
