import AppKit
import XCTest
@testable import double_finder

final class ProgressSpeedTests: XCTestCase {
    @MainActor
    private func visibleBar(in view: NSView) throws -> NSProgressIndicator {
        func bars(_ view: NSView) -> [NSProgressIndicator] {
            if view.isHidden { return [] }
            if let bar = view as? NSProgressIndicator { return [bar] }
            return view.subviews.flatMap(bars)
        }
        let visible = bars(view)
        XCTAssertEqual(visible.count, 1)
        return try XCTUnwrap(visible.first)
    }

    // On macOS 26 the bar can report the correct doubleValue while still
    // drawing the preparation animation. Check the fill on either side of 79%.
    @MainActor
    private func assertDownloadFill(in view: NSView) throws {
        let bar = try visibleBar(in: view)
        XCTAssertFalse(bar.isIndeterminate)
        XCTAssertEqual(bar.doubleValue / bar.maxValue, 0.792, accuracy: 0.001)
        guard #available(macOS 26, *) else { return }
        let layer = try XCTUnwrap(bar.layer)
        let width = Int(bar.bounds.width), height = Int(bar.bounds.height)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        layer.render(in: try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap)).cgContext)
        let fill = try XCTUnwrap(bitmap.colorAt(x: width * 7 / 10, y: height / 2))
        let track = try XCTUnwrap(bitmap.colorAt(x: width * 9 / 10, y: height / 2))
        XCTAssertNotEqual(fill, track, "A 79% download should fill the bar past 70% and stop before 90%")
    }

    @MainActor
    func testDownloadSheetFillsFromBytesAfterPreparing() throws {
        _ = NSApplication.shared
        let op = FileOperation(type: .copy, sources: [])
        op.indeterminate = true
        op.transferUnitsProvider = { [] }
        let sheet = ProgressSheet(operation: op)
        let window = try XCTUnwrap(sheet.window)
        let content = try XCTUnwrap(window.contentView)
        window.alphaValue = 0
        window.orderBack(nil)
        defer {
            op.isComplete = true
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
            window.orderOut(nil)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        XCTAssertTrue(try visibleBar(in: content).isIndeterminate)

        op.indeterminate = false
        op.totalUnits = 3
        op.completedUnits = 2
        op.totalBytes = 528_300_000
        op.reportBytes(418_400_000)
        let labels = content.subviews.compactMap { $0 as? NSTextField }
        let deadline = Date(timeIntervalSinceNow: 1.5)
        while Date() < deadline && !labels.contains(where: { $0.stringValue == "79%" }) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        XCTAssertTrue(labels.contains { $0.stringValue == "79%" })
        try assertDownloadFill(in: content)
    }

    @MainActor
    func testQueuedDownloadFillsAfterPreparing() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 32),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let widget = QueueCompactView()
        window.contentView = widget
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        widget.update(symbol: "arrow.down.circle", name: "Preparing", fraction: nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        XCTAssertTrue(try visibleBar(in: widget).isIndeterminate)
        widget.update(symbol: "arrow.down.circle", name: "sample.zip", fraction: 0.792)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        try assertDownloadFill(in: widget)
    }

    func testRateSurvivesGapsBetweenAcknowledgementsAndExpiresOnStall() {
        var sampler = TransferRateSampler()
        XCTAssertEqual(sampler.sample(0, at: 10), 0)
        XCTAssertEqual(sampler.sample(1000, at: 11), 1000)
        XCTAssertEqual(sampler.sample(1000, at: 12), 1000)
        XCTAssertEqual(sampler.sample(3000, at: 13), 1000)
        XCTAssertEqual(sampler.sample(3000, at: 18), 0)
        XCTAssertEqual(sampler.sample(0, at: 19), 0)
        XCTAssertEqual(sampler.sample(500, at: 20), 500)
    }

    @MainActor
    func testUploadSheetShowsPercentageSpeedAndRemainingTimeBesideLongFilename() throws {
        _ = NSApplication.shared
        let op = FileOperation(type: .copy, sources: [])
        op.totalBytes = 100_000
        op.currentFile = String(repeating: "long-", count: 60) + ".zip"
        op.bytesTransferred = { op.transferredBytes }
        defer { op.bytesTransferred = nil }
        let sheet = ProgressSheet(operation: op)
        let content = try XCTUnwrap(sheet.window?.contentView)
        let labels = content.subviews.compactMap { $0 as? NSTextField }
        let bar = try visibleBar(in: content)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        op.reportBytes(25_000)
        let deadline = Date(timeIntervalSinceNow: 1.5)
        while Date() < deadline && !labels.contains(where: { $0.stringValue.contains("/s") }) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        XCTAssertFalse(bar.isIndeterminate)
        XCTAssertEqual(bar.doubleValue / bar.maxValue, 0.25, accuracy: 0.001)
        XCTAssertTrue(labels.contains { $0.stringValue.contains("25%") })
        let stats = try XCTUnwrap(labels.first { $0.stringValue.contains("/s") })
        XCTAssertFalse(stats.stringValue.contains(op.currentFile))
        XCTAssertNotNil(stats.stringValue.range(of: #"[0-9]+:[0-9]{2}"#, options: .regularExpression))
        content.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(stats.intrinsicContentSize.width, stats.frame.width + 1)
        op.isComplete = true
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    }

    // Byte mode: sizes known → byte/sec readout.
    func testByteRateShowsPerSecond() {
        let s = ProgressSheet.speedText(totalBytes: 10_000_000, bytesRate: 1_048_576, filesRate: 0)
        XCTAssertTrue(s.hasSuffix("/s"), "expected a /s speed, got \(s)")
        XCTAssertTrue(s.contains("MB") || s.contains("KB") || s.contains("B"), "got \(s)")
        XCTAssertNotEqual(s, "—")
    }

    // Sizes known but no rate yet (first tick) → dash, not a bogus 0.
    func testByteRateZeroShowsDash() {
        XCTAssertEqual(ProgressSheet.speedText(totalBytes: 5000, bytesRate: 0, filesRate: 0), "—")
    }

    // No sizes (e.g. some S3 folder listings) → files/sec fallback so a speed still shows.
    func testFilesPerSecondFallback() {
        let s = ProgressSheet.speedText(totalBytes: 0, bytesRate: 0, filesRate: 1500.4)
        XCTAssertTrue(s.contains("1500"), "expected files/s count, got \(s)")
        XCTAssertNotEqual(s, "—")
    }

    func testFilesRateZeroShowsDash() {
        XCTAssertEqual(ProgressSheet.speedText(totalBytes: 0, bytesRate: 0, filesRate: 0), "—")
    }

    // totalBytes>0 always takes the byte branch even if a filesRate is passed.
    func testByteModeIgnoresFilesRate() {
        let s = ProgressSheet.speedText(totalBytes: 1000, bytesRate: 2048, filesRate: 999)
        XCTAssertTrue(s.hasSuffix("/s"))
        XCTAssertFalse(s.contains("999"))
    }
}
