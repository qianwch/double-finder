import AppKit
import XCTest
@testable import double_finder

final class ProgressSpeedTests: XCTestCase {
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
        let bar = try XCTUnwrap(content.subviews.compactMap { $0 as? NSProgressIndicator }.first)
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
