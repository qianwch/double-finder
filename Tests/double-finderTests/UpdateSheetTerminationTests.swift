import XCTest
@testable import double_finder

final class UpdateSheetTerminationTests: XCTestCase {
    func testInstallCallbackAllowsAsyncQuitAndCleanup() throws {
        try exercise(approve: true)
    }

    func testCancelQuitKeepsTemporaryCopyAndWindow() throws {
        try exercise(approve: false)
    }

    /// Compile the actual UpdateSheet into an isolated AppKit process. Its
    /// NSApplication.run/terminateLater loop exposes main-queue reentrancy
    /// starvation that XCTest's async executor cannot reproduce on its own.
    private func exercise(approve: Bool) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("df-update-quit-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let owned = root.appendingPathComponent("owned-temporary-copy")
        try Data("temporary data".utf8).write(to: owned)
        let main = root.appendingPathComponent("main.swift")
        try #"""
        import AppKit
        func tr(_ value: String) -> String { value }
        func mark(_ value: String) { FileHandle.standardOutput.write(Data((value + "\n").utf8)) }
        @MainActor final class Delegate: NSObject, NSApplicationDelegate {
            var parent: NSWindow!
            func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
                Task { @MainActor in
                    mark("prepare")
                    let approve = CommandLine.arguments[2] == "approve"
                    if approve {
                        let path = CommandLine.arguments[1]
                        do {
                            try await Task.detached { try FileManager.default.removeItem(atPath: path) }.value
                            mark("cleaned")
                        } catch { exit(71) }
                    }
                    sender.reply(toApplicationShouldTerminate: approve)
                    if !approve {
                        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                            mark("cancelled")
                            exit(MainActor.assumeIsolated { self.parent.isVisible ? 0 : 72 })
                        }
                    }
                }
                return .terminateLater
            }
            func applicationWillTerminate(_ notification: Notification) { mark("willTerminate") }
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = Delegate()
            app.delegate = delegate
            app.setActivationPolicy(.prohibited)
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            delegate.parent = parent
            parent.alphaValue = 0
            parent.orderFront(nil)
            let sheet = UpdateSheet()
            sheet.window?.alphaValue = 0
            sheet.onInstall = {
                guard parent.attachedSheet == nil else { mark("sheet still attached"); exit(73) }
                mark("install")
                app.terminate(nil)
            }
            sheet.beginSheet(on: parent)
            sheet.showReady(version: "test", notes: "")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                let buttons = sheet.window?.contentView?.subviews.compactMap { $0 as? NSButton } ?? []
                guard let install = buttons.first(where: { $0.title == "Restart & Install" }) else { exit(74) }
                install.performClick(nil)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { mark("watchdog"); exit(70) }
            withExtendedLifetime((delegate, sheet)) { app.run() }
        }
        """#.write(to: main, atomically: true, encoding: .utf8)
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sheetSource = sourceRoot.appendingPathComponent("Sources/double-finder/Utils/Update/UpdateSheet.swift")
        let executable = root.appendingPathComponent("UpdateQuitProbe")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["swiftc", "-swift-version", "5", sheetSource.path, main.path, "-o", executable.path]
        let errors = Pipe()
        compiler.standardError = errors
        try compiler.run()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0, String(decoding: diagnostics, as: UTF8.self))
        guard compiler.terminationStatus == 0 else { return }

        let probe = Process()
        probe.executableURL = executable
        probe.arguments = [owned.path, approve ? "approve" : "cancel"]
        let output = Pipe()
        probe.standardOutput = output
        probe.standardError = FileHandle.nullDevice
        try probe.run()
        let events = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        probe.waitUntilExit()
        XCTAssertEqual(probe.terminationStatus, 0, events)
        XCTAssertEqual(events, approve ? "install\nprepare\ncleaned\nwillTerminate\n" : "install\nprepare\ncancelled\n")
        XCTAssertEqual(fm.fileExists(atPath: owned.path), !approve,
                       "Cleanup must complete before approved exit and must not run after cancellation")
    }
}
