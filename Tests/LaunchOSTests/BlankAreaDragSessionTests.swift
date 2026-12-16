import XCTest
import CoreGraphics
@testable import LaunchOS

final class BlankAreaDragSessionTests: XCTestCase {
    private func session(page: Int = 1, count: Int = 3, allowed: Bool = true, selects: Bool = false) -> BlankAreaDragSession {
        BlankAreaDragSession(initialPage: page, pageCount: count, width: 1000, allowsPaging: allowed, selects: selects)
    }

    func testTapAndDragReturningToOriginStayDistinct() {
        var s = session()
        s.update(CGSize(width: 2, height: 1))
        XCTAssertTrue(s.isTap)
        s.update(CGSize(width: 20, height: 1))
        s.update(.zero)
        XCTAssertFalse(s.isTap)
        XCTAssertEqual(s.mode, .paging)
    }

    func testVerticalIntentCannotBecomePagingOrDismissal() {
        var s = session()
        s.update(CGSize(width: 2, height: 8))
        s.update(CGSize(width: 200, height: 8))
        XCTAssertEqual(s.mode, .ignored)
        XCTAssertFalse(s.isTap)
        XCTAssertEqual(s.targetPage(translation: 200), 1)
    }

    func testCommandDragSelectsWithoutPaging() {
        var s = session(selects: true)
        s.update(CGSize(width: -100, height: 1))
        XCTAssertEqual(s.mode, .marquee)
        XCTAssertEqual(s.offset(for: -100), 0)
        XCTAssertEqual(s.targetPage(translation: -100), 1)
    }

    func testDistanceThresholdAndOnePageLimit() {
        var s = session()
        s.update(CGSize(width: -12, height: 1))
        XCTAssertEqual(s.targetPage(translation: -12), 1)
        XCTAssertEqual(s.targetPage(translation: -50), 1)
        XCTAssertEqual(s.targetPage(translation: -51), 2)
        XCTAssertEqual(s.targetPage(translation: -2000), 2)
        XCTAssertEqual(s.offset(for: -2000), -1000)
        XCTAssertEqual(s.targetPage(translation: -12), 1)
    }

    func testEdgesRubberBandAndNeverWrap() {
        var first = session(page: 0)
        first.update(CGSize(width: 100, height: 0))
        XCTAssertEqual(first.offset(for: 72), 72)
        XCTAssertEqual(first.targetPage(translation: 100), 0)
        var last = session(page: 2)
        last.update(CGSize(width: -100, height: 0))
        XCTAssertEqual(last.offset(for: -72), -72)
        XCTAssertEqual(last.targetPage(translation: -100), 2)
        var single = session(page: 0, count: 1)
        single.update(CGSize(width: -100, height: 0))
        XCTAssertEqual(single.targetPage(translation: -100), 0)
    }

    func testSearchAndOtherModesCannotPage() {
        var s = session(allowed: false)
        s.update(CGSize(width: 200, height: 0))
        XCTAssertEqual(s.mode, .ignored)
        XCTAssertEqual(s.targetPage(translation: 200), 1)
        XCTAssertFalse(s.isTap)
    }
}
