import XCTest
import AppKit
@testable import double_finder

final class PanelZoomTests: XCTestCase {
    @MainActor
    func testArrowKeysKeepFourPointStepsWithoutTicks() {
        let slider = PanelZoomSlider(value: 24, minValue: 16, maxValue: 48, target: nil, action: nil)
        slider.altIncrementValue = 4
        for (key, character, expected): (UInt16, String, Double) in
            [(124, "\u{F703}", 28), (123, "\u{F702}", 24),
             (126, "\u{F700}", 28), (125, "\u{F701}", 24)] {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .function,
                                        timestamp: 0, windowNumber: 0, context: nil,
                                        characters: character, charactersIgnoringModifiers: character,
                                        isARepeat: false, keyCode: key)!
            slider.keyDown(with: event)
            XCTAssertEqual(slider.doubleValue, expected)
        }
    }

    func testSliderValuesSnapToTheExistingFourPointSteps() {
        for (value, expected) in [(16.0, 16), (17.9, 16), (18.0, 20),
                                  (24.8, 24), (26.1, 28), (45.9, 44), (46.0, 48)] {
            XCTAssertEqual(AppSettings.iconSize(forZoomSliderValue: value), expected)
        }
    }

    func testSliderValuesStayWithinTheSupportedSizeRange() {
        XCTAssertEqual(AppSettings.iconSize(forZoomSliderValue: -10), 16)
        XCTAssertEqual(AppSettings.iconSize(forZoomSliderValue: 100), 48)
    }
}
