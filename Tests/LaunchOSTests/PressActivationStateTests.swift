import XCTest
@testable import LaunchOS

final class PressActivationStateTests: XCTestCase {
    func testLongPressReleaseNeverActivates() {
        var press = PressActivationState()
        press.begin()
        press.longPressFired()
        XCTAssertFalse(press.consumeClick())
    }

    func testClickIsConsumedExactlyOnce() {
        var press = PressActivationState()
        press.begin()
        XCTAssertTrue(press.consumeClick())
        XCTAssertFalse(press.consumeClick())
    }

    func testCancellationAndNextPress() {
        var press = PressActivationState()
        press.begin()
        press.cancel()
        XCTAssertFalse(press.consumeClick())
        press.begin()
        XCTAssertTrue(press.consumeClick())
    }
}
