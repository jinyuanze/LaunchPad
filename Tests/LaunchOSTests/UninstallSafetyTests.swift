import XCTest
@testable import LaunchOS

final class UninstallSafetyTests: XCTestCase {
    func testCandidatesRequireKnownIdentifierBoundaries() {
        func match(_ entry: String, directory: String = "Caches", id: String = "com.vendor.app") -> UninstallMatchConfidence? {
            UninstallCandidateMatcher.confidence(entry: entry, subdirectory: directory,
                                                  bundleID: id, names: ["Demo"])
        }
        XCTAssertEqual(match("com.vendor.app"), .bundleIdentifier)
        XCTAssertNil(match("com.vendor.app2"))
        XCTAssertNil(match("another.com.vendor.app"))
        XCTAssertNil(match("com.vendor.app.helper"))
        XCTAssertNil(match("unrelated", id: ""))
        XCTAssertEqual(match("com.vendor.app.plist", directory: "Preferences"), .bundleIdentifier)
        XCTAssertNil(match("com.vendor.app.plist", directory: "Caches"))
        XCTAssertEqual(match("com.vendor.app.550e8400-e29b-41d4-a716-446655440000.plist", directory: "Preferences/ByHost"), .bundleIdentifier)
        XCTAssertNil(match("com.vendor.app.helper.plist", directory: "Preferences/ByHost"))
        XCTAssertEqual(match("com.vendor.app.savedState", directory: "Saved Application State"), .bundleIdentifier)
        XCTAssertEqual(match("Demo"), .nameOnly)
        XCTAssertEqual(match("TEAM.com.vendor.app", directory: "Group Containers"), .sharedContainer)
        XCTAssertEqual(match("com.vendor.app", directory: "Application Scripts"), .sharedContainer)
        XCTAssertFalse(UninstallMatchConfidence.nameOnly.selectedByDefault)
        XCTAssertFalse(UninstallMatchConfidence.sharedContainer.selectedByDefault)
    }

    func testTrashOperationsUseTemporaryFixturesAndDeduplicateChildren() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Demo.app")
        let cache = root.appendingPathComponent("cache")
        let child = cache.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let trash = root.appendingPathComponent("FixtureTrash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        var moved: [String] = []
        let operations = UninstallFileOperations(exists: { FileManager.default.fileExists(atPath: $0.path) }, moveToTrash: { url in
            moved.append(url.path)
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        })
        let result = UninstallExecutor.perform(paths: [cache.path, child.path, cache.path], applicationURL: app, operations: operations)
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(result.removedApplication)
        XCTAssertEqual(moved, [cache.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent("cache/child").path))
    }

    func testPartialFailureDoesNotPretendApplicationWasRemoved() {
        let app = URL(fileURLWithPath: "/fixture/Demo.app")
        var existing = Set([app.path, "/fixture/cache"])
        let operations = UninstallFileOperations(exists: { existing.contains($0.path) }, moveToTrash: { url in
            if url == app { throw CocoaError(.fileWriteNoPermission) }
            existing.remove(url.path)
        })
        let result = UninstallExecutor.perform(paths: Array(existing), applicationURL: app, operations: operations)
        XCTAssertFalse(result.succeeded)
        XCTAssertFalse(result.removedApplication)
        XCTAssertEqual(result.failures.map(\.path), [app.path])
        XCTAssertEqual(result.removedPaths, ["/fixture/cache"])
    }

    func testApplicationRemovalIsRecordedEvenWhenResidualCleanupFails() {
        let app = URL(fileURLWithPath: "/fixture/Demo.app")
        var existing = Set([app.path, "/fixture/cache"])
        let operations = UninstallFileOperations(exists: { existing.contains($0.path) }, moveToTrash: { url in
            if url != app { throw CocoaError(.fileWriteNoPermission) }
            existing.remove(url.path)
        })
        let result = UninstallExecutor.perform(paths: Array(existing), applicationURL: app, operations: operations)
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.removedApplication)
        XCTAssertEqual(result.failures.map(\.path), ["/fixture/cache"])
    }

    func testSuccessfulAPIReturnStillRequiresFileToDisappear() {
        let app = URL(fileURLWithPath: "/fixture/Demo.app")
        let result = UninstallExecutor.perform(paths: [app.path], applicationURL: app,
            operations: .init(exists: { _ in true }, moveToTrash: { _ in }))
        XCTAssertFalse(result.succeeded)
        XCTAssertFalse(result.removedApplication)
        XCTAssertEqual(result.failures.count, 1)
    }

    func testLateErrorAfterMoveUsesActualSourceState() {
        let app = URL(fileURLWithPath: "/fixture/Demo.app")
        var exists = true
        let result = UninstallExecutor.perform(paths: [app.path], applicationURL: app,
            operations: .init(exists: { _ in exists }, moveToTrash: { _ in
                exists = false
                throw CocoaError(.fileWriteUnknown)
            }))
        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.removedApplication)
        XCTAssertTrue(result.failures.isEmpty)
    }

    func testLiveExistenceCheckPreservesDanglingSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("missing"))
        XCTAssertTrue(UninstallFileOperations.live.exists(link))
        XCTAssertFalse(UninstallFileOperations.live.exists(root.appendingPathComponent("missing")))
    }

    @MainActor
    func testResidueOnlyDoesNotTerminateApplicationOrRemoveLayoutRecord() async throws {
        let app = makeApp("A")
        let cache = "/fixture/cache"
        var existing = Set([app.url.path, cache])
        var removedIDs: [String] = []
        var prepared = false
        let manager = AppUninstallManager(scanner: { _ in
            [.init(path: cache, category: .caches, sizeBytes: 1, isSelected: true)]
        }, fileOperations: .init(exists: { existing.contains($0.path) }, moveToTrash: { existing.remove($0.path) }),
           removeRecord: { removedIDs.append($0.id) }, prepareApplicationRemoval: { _ in prepared = true; return true })
        manager.scanRelatedFiles(for: app)
        try await waitUntil { !manager.isScanning }
        var succeeded: Bool?
        manager.performUninstall { succeeded = $0 }
        try await waitUntil { succeeded != nil }
        XCTAssertEqual(succeeded, true)
        XCTAssertFalse(prepared)
        XCTAssertTrue(removedIDs.isEmpty)
        XCTAssertTrue(existing.contains(app.url.path))
    }

    @MainActor
    func testFailedApplicationRemovalKeepsRecordAndErrorVisible() async throws {
        let app = makeApp("A")
        var removedIDs: [String] = []
        let manager = AppUninstallManager(scanner: { app in
            [.init(path: app.url.path, category: .application, sizeBytes: 1, confidence: .application)]
        }, fileOperations: .init(exists: { _ in true }, moveToTrash: { _ in throw CocoaError(.fileWriteNoPermission) }),
           removeRecord: { removedIDs.append($0.id) }, prepareApplicationRemoval: { _ in true })
        manager.scanRelatedFiles(for: app)
        try await waitUntil { !manager.isScanning }
        var succeeded: Bool?
        manager.performUninstall { succeeded = $0 }
        try await waitUntil { succeeded != nil }
        XCTAssertEqual(succeeded, false)
        XCTAssertTrue(removedIDs.isEmpty)
        XCTAssertEqual(manager.items.count, 1)
        XCTAssertTrue(manager.errorMessage?.contains(app.url.path) == true)
    }

    @MainActor
    func testPartialFailureCanRetryWithoutRemovingRecordTwice() async throws {
        let app = makeApp("A")
        let cache = "/fixture/cache"
        var existing = Set([app.url.path, cache])
        var failCache = true
        var removedIDs: [String] = []
        let manager = AppUninstallManager(scanner: { app in
            [.init(path: app.url.path, category: .application, sizeBytes: 1, confidence: .application),
             .init(path: cache, category: .caches, sizeBytes: 1, isSelected: true)]
        }, fileOperations: .init(exists: { existing.contains($0.path) }, moveToTrash: { url in
            if url.path == cache && failCache { throw CocoaError(.fileWriteNoPermission) }
            existing.remove(url.path)
        }), removeRecord: { removedIDs.append($0.id) }, prepareApplicationRemoval: { _ in true })
        manager.scanRelatedFiles(for: app)
        try await waitUntil { !manager.isScanning }
        var succeeded: Bool?
        manager.performUninstall { succeeded = $0 }
        try await waitUntil { succeeded != nil }
        XCTAssertEqual(succeeded, false)
        XCTAssertEqual(removedIDs, ["A"])
        XCTAssertEqual(manager.items.map(\.path), [cache])
        failCache = false
        succeeded = nil
        manager.performUninstall { succeeded = $0 }
        try await waitUntil { succeeded != nil }
        XCTAssertEqual(succeeded, true)
        XCTAssertEqual(removedIDs, ["A"])
        XCTAssertTrue(manager.items.isEmpty)
        XCTAssertNil(manager.errorMessage)
    }

    @MainActor
    func testRunningApplicationBlocksDeletionUntilRetry() async throws {
        let app = makeApp("A")
        var hasExited = false
        var trashed: [String] = []
        let manager = AppUninstallManager(scanner: { app in
            [.init(path: app.url.path, category: .application, sizeBytes: 1, confidence: .application)]
        }, fileOperations: .init(exists: { !trashed.contains($0.path) }, moveToTrash: { trashed.append($0.path) }),
           removeRecord: { _ in }, prepareApplicationRemoval: { _ in hasExited })
        manager.scanRelatedFiles(for: app)
        try await waitUntil { !manager.isScanning }
        var succeeded: Bool?
        manager.performUninstall { succeeded = $0 }
        XCTAssertEqual(succeeded, false)
        XCTAssertTrue(trashed.isEmpty)
        XCTAssertNotNil(manager.errorMessage)
        hasExited = true
        succeeded = nil
        manager.performUninstall { succeeded = $0 }
        try await waitUntil { succeeded != nil }
        XCTAssertEqual(succeeded, true)
        XCTAssertEqual(trashed, [app.url.path])
    }

    @MainActor
    func testClosingWindowInvalidatesPendingScanAndDeletion() async throws {
        let release = DispatchSemaphore(value: 0)
        let returned = expectation(description: "Scan returned")
        let manager = AppUninstallManager(scanner: { app in
            _ = release.wait(timeout: .now() + 2)
            returned.fulfill()
            return [.init(path: app.url.path, category: .application, sizeBytes: 1, confidence: .application)]
        }, removeRecord: { _ in XCTFail("No removal requested") })
        manager.scanRelatedFiles(for: makeApp("A"))
        manager.cancelScan()
        release.signal()
        await fulfillment(of: [returned], timeout: 2)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(manager.targetApp)
        XCTAssertTrue(manager.items.isEmpty)
        var succeeded: Bool?
        manager.performUninstall { succeeded = $0 }
        XCTAssertEqual(succeeded, false)
    }

    @MainActor
    func testOldScanCannotReplaceNewTargetOrEnableRemovalEarly() async throws {
        let releaseA = DispatchSemaphore(value: 0)
        let returnedA = expectation(description: "A returned")
        let manager = AppUninstallManager(scanner: { app in
            if app.id == "A" { _ = releaseA.wait(timeout: .now() + 2); returnedA.fulfill() }
            return [.init(path: app.url.path, category: .application, sizeBytes: 1, confidence: .application)]
        }, removeRecord: { _ in XCTFail("No removal requested") })
        manager.scanRelatedFiles(for: makeApp("A"))
        manager.scanRelatedFiles(for: makeApp("B"))
        try await waitUntil { !manager.isScanning }
        XCTAssertEqual(manager.targetApp?.id, "B")
        releaseA.signal()
        await fulfillment(of: [returnedA], timeout: 2)
        // Let the completion enqueued by the background scan reach the main queue.
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(manager.items.map(\.path), ["/fixture/B.app"])
        XCTAssertEqual(manager.targetApp?.id, "B")
        XCTAssertFalse(manager.isScanning)
    }

    func testCancelledScanAndEarlierGenerationAreRejected() {
        var token = UninstallScanToken()
        let first = token.begin(applicationID: "A")
        let second = token.begin(applicationID: "A")
        XCTAssertFalse(token.accepts(first, applicationID: "A"))
        XCTAssertFalse(token.accepts(second, applicationID: "B"))
        XCTAssertTrue(token.accepts(second, applicationID: "A"))
        token.cancel()
        XCTAssertFalse(token.accepts(second, applicationID: "A"))
    }

    private func makeApp(_ id: String) -> LaunchpadApp {
        .init(id: id, name: id, defaultName: id, alias: nil, bundleId: "com.fixture." + id,
              bundleName: id, url: URL(fileURLWithPath: "/fixture/\(id).app"), category: "",
              version: "1", build: "1", order: 0, hidden: false, addedDate: .distantPast,
              lastOpenedDate: .distantPast, isSourceUnavailable: false)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(condition(), "Asynchronous operation did not complete")
    }
}
