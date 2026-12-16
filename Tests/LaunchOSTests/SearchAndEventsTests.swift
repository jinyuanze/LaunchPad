import XCTest
@testable import LaunchOS

final class SearchAndEventsTests: XCTestCase {
    func testChineseFullNameAndInitials() {
        let app = makeApp("cn", name: "微信")
        XCTAssertEqual(app.searchScore(for: "微信"), 1000)
        XCTAssertEqual(app.searchScore(for: "weixin"), 450)
        XCTAssertEqual(app.searchScore(for: "wx"), 350)
        XCTAssertEqual(app.searchScore(for: "unknown"), 0)
    }

    func testRenameInvalidatesCachedFields() {
        var app = makeApp("same-id", name: "Terminal")
        XCTAssertEqual(app.searchScore(for: "Terminal"), 1000)
        app.name = "Calculator"
        app.defaultName = "Calculator"
        app.bundleName = "Calculator"
        app.bundleId = "app.calculator"
        XCTAssertEqual(app.searchScore(for: "Terminal"), 0)
        app.alias = "我的工具"
        XCTAssertEqual(app.searchScore(for: "wdgj"), 350)
        XCTAssertEqual(app.searchScore(for: "Calculator"), 1000)
    }

    func testRankingUsesStableOrderAndDeduplicatesIDs() {
        let first = makeApp("a", name: "First Tool")
        let second = makeApp("b", name: "Second Tool")
        let exact = makeApp("c", name: "Tool")
        XCTAssertEqual(AppSearchIndex.ranked([second, first, exact, first], query: "tool").map(\.id), ["c", "b", "a"])
        XCTAssertTrue(AppSearchIndex.ranked([first], query: "  ").isEmpty)
    }

    @MainActor
    func testBurstEventsOnlyTriggerOneScan() async throws {
        var scans = 0
        let coalescer = ScanEventCoalescer(delay: 0.02) { scans += 1 }
        for _ in 0..<100 { coalescer.schedule() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(scans, 1)
    }

    @MainActor
    func testCancelledEventsCannotTriggerStaleScan() async throws {
        var scans = 0
        let coalescer = ScanEventCoalescer(delay: 0.02) { scans += 1 }
        coalescer.schedule()
        coalescer.cancel()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(scans, 0)
        coalescer.schedule()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(scans, 1)
    }

    private func makeApp(_ id: String, name: String) -> LaunchpadApp {
        LaunchpadApp(id: id, name: name, defaultName: name, alias: nil, bundleId: "example.\(id)",
            bundleName: name, url: URL(fileURLWithPath: "/fixture/\(id).app"), category: "",
            version: "1", build: "1", order: 0, hidden: false, addedDate: .distantPast,
            lastOpenedDate: .distantPast, isSourceUnavailable: false)
    }
}
