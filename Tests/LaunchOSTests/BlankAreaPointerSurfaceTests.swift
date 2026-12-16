import XCTest
import AppKit
@testable import LaunchOS

final class BlankAreaPointerSurfaceTests: XCTestCase {
    private func mouse(_ type: NSEvent.EventType, x: CGFloat = 100, y: CGFloat = 200) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                          timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                          clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
    }

    func testNativeClickEndsWithoutAnyDragCallback() {
        let view = BlankAreaPointerSurface.PointerView()
        var events: [BlankAreaPointerSurface.Event] = []
        view.onEvent = { events.append($0) }
        view.mouseDown(with: mouse(.leftMouseDown))
        view.mouseUp(with: mouse(.leftMouseUp))
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].phase, .began)
        XCTAssertEqual(events[1].phase, .ended)
        XCTAssertEqual(events[0].id, events[1].id)
        XCTAssertEqual(events[1].start, events[1].location)
    }

    func testNativePageDragThenImmediateClickHasIndependentLifetime() {
        let view = BlankAreaPointerSurface.PointerView()
        var events: [BlankAreaPointerSurface.Event] = []
        view.onEvent = { events.append($0) }
        view.mouseDown(with: mouse(.leftMouseDown, x: 300))
        view.mouseDragged(with: mouse(.leftMouseDragged, x: 100))
        view.mouseUp(with: mouse(.leftMouseUp, x: 100))
        view.mouseDown(with: mouse(.leftMouseDown, x: 110))
        view.mouseUp(with: mouse(.leftMouseUp, x: 110))
        XCTAssertEqual(events.count, 5)
        XCTAssertTrue(events[2].id != events[3].id)
        XCTAssertEqual(events[3].id, events[4].id)
        XCTAssertEqual(events[4].phase, .ended)
        XCTAssertEqual(events[4].start, events[4].location)
        XCTAssertEqual(events[1].location.x - events[1].start.x, -200)
    }

    func testNativeCancellationEndsOnceAndNextClickStillEnds() {
        let view = BlankAreaPointerSurface.PointerView()
        var events: [BlankAreaPointerSurface.Event] = []
        view.onEvent = { events.append($0) }
        view.mouseDown(with: mouse(.leftMouseDown))
        view.cancel()
        view.cancel()
        view.mouseUp(with: mouse(.leftMouseUp))
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[1].phase, .cancelled)
        view.mouseDown(with: mouse(.leftMouseDown))
        view.mouseUp(with: mouse(.leftMouseUp))
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[3].phase, .ended)
        XCTAssertTrue(events[1].id != events[3].id)
    }
}
