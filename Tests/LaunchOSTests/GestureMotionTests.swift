import XCTest
@testable import LaunchOS

final class GestureMotionTests: XCTestCase {
    func testPinchTriggersOnlyOnceUntilFingersLift() {
        var recognizer = GestureMotionRecognizer()
        XCTAssertNil(recognizer.process(fingerCount: 4, averageDistance: 0.2,
            preference: .four, isVisible: false, now: 1))
        XCTAssertEqual(recognizer.process(fingerCount: 4, averageDistance: 0.17,
            preference: .four, isVisible: false, now: 1.1), .show)
        // Still holding the same fingers must not hide the newly opened window.
        XCTAssertNil(recognizer.process(fingerCount: 4, averageDistance: 0.3,
            preference: .four, isVisible: true, now: 2))
        XCTAssertNil(recognizer.process(fingerCount: 0, averageDistance: 0,
            preference: .four, isVisible: true, now: 2.1))
        XCTAssertNil(recognizer.process(fingerCount: 4, averageDistance: 0.2,
            preference: .four, isVisible: true, now: 2.2))
        XCTAssertEqual(recognizer.process(fingerCount: 4, averageDistance: 0.23,
            preference: .four, isVisible: true, now: 2.3), .hide)
    }

    func testWrongFingerCountAndDisabledModeResetTracking() {
        var recognizer = GestureMotionRecognizer()
        XCTAssertNil(recognizer.process(fingerCount: 3, averageDistance: 0.2,
            preference: .three, isVisible: false, now: 1))
        XCTAssertNil(recognizer.process(fingerCount: 4, averageDistance: 0.1,
            preference: .three, isVisible: false, now: 2))
        XCTAssertEqual(recognizer.state, .idle)
        XCTAssertNil(recognizer.process(fingerCount: 3, averageDistance: 0.1,
            preference: .three, isVisible: false, now: 3))
        XCTAssertNil(recognizer.process(fingerCount: 3, averageDistance: 0.05,
            preference: .off, isVisible: false, now: 4))
        XCTAssertEqual(recognizer.state, .idle)
    }

    func testInvalidDistanceDoesNotPoisonNextGesture() {
        var recognizer = GestureMotionRecognizer()
        XCTAssertNil(recognizer.process(fingerCount: 4, averageDistance: .nan,
            preference: .four, isVisible: false, now: 1))
        XCTAssertNil(recognizer.process(fingerCount: 4, averageDistance: 0.2,
            preference: .four, isVisible: false, now: 2))
        XCTAssertEqual(recognizer.process(fingerCount: 4, averageDistance: 0.17,
            preference: .four, isVisible: false, now: 3), .show)
    }

    func testCooldownAppliesAcrossSeparateGestures() {
        var recognizer = GestureMotionRecognizer()
        _ = recognizer.process(fingerCount: 4, averageDistance: 0.2,
            preference: .four, isVisible: false, now: 1)
        XCTAssertEqual(recognizer.process(fingerCount: 4, averageDistance: 0.17,
            preference: .four, isVisible: false, now: 1.1), .show)
        recognizer.reset()
        XCTAssertNil(recognizer.process(fingerCount: 4, averageDistance: 0.2,
            preference: .four, isVisible: true, now: 1.2))
        XCTAssertEqual(recognizer.state, .idle)
        XCTAssertNil(recognizer.process(fingerCount: 4, averageDistance: 0.2,
            preference: .four, isVisible: true, now: 2))
        XCTAssertEqual(recognizer.process(fingerCount: 4, averageDistance: 0.23,
            preference: .four, isVisible: true, now: 2.1), .hide)
    }

    func testStoppedAndSupersededHardwareFramesAreRejected() throws {
        let session = GestureFrameSession()
        XCTAssertNil(session.token())
        session.begin()
        let first = try XCTUnwrap(session.token())
        XCTAssertTrue(session.accepts(first))
        session.end()
        XCTAssertFalse(session.accepts(first))
        XCTAssertNil(session.token())
        session.begin()
        let second = try XCTUnwrap(session.token())
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(session.accepts(first))
        XCTAssertTrue(session.accepts(second))
    }
}
