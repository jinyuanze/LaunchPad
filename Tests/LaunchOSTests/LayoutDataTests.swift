import XCTest
import Foundation
import CoreData
@testable import LaunchOS

final class LayoutDataTests: XCTestCase {
    private func app(_ id: String, path: String, bundle: String = "test.app") -> LaunchpadApp {
        LaunchpadApp(id: id, name: id, defaultName: id, alias: "alias-\(id)", bundleId: bundle,
            bundleName: id, url: URL(fileURLWithPath: path), category: "", version: "1", build: "1",
            order: 0, hidden: false, addedDate: .distantPast, lastOpenedDate: .distantPast,
            isSourceUnavailable: false)
    }
    private func group(_ id: String, _ apps: [LaunchpadApp], folder: Bool = false, order: Int = 0) -> LaunchpadGroup {
        LaunchpadGroup(id: id, name: id, isFolder: folder, page: 0, order: order, apps: apps)
    }
    private func context() throws -> NSManagedObjectContext {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: PersistenceController.buildManagedObjectModel())
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return context
    }
    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("launchos-layout-tests-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }
    private func writeApp(_ root: URL, relativePath: String, bundle: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundle,
            "CFBundleName": "Synthetic", "CFBundlePackageType": "APPL", "CFBundleVersion": "3"],
            format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }

    func testOfflineRecordsAndSingleAppFolderSurviveIndefinitely() {
        let a = app("a", path: "/Volumes/Offline/A.app")
        let h = app("h", path: "/Volumes/Offline/H.app", bundle: "test.hidden")
        var reconciler = LayoutReconciler()
        let scan = ApplicationScanResult(apps: [:], successfulSourcePaths: ["/Applications"])
        let first = reconciler.reconcile(groups: [group("folder", [a], folder: true)], hidden: [h], scan: scan, capacity: 35)
        let later = reconciler.reconcile(groups: first.groups, hidden: first.hidden, scan: scan, capacity: 35,
            now: Date().addingTimeInterval(1000))
        XCTAssertEqual(later.groups.first?.isFolder, true)
        XCTAssertEqual(later.groups.first?.apps.first?.alias, a.alias)
        XCTAssertEqual(later.groups.first?.apps.first?.isSourceUnavailable, true)
        XCTAssertEqual(later.hidden.first?.id, h.id)
        XCTAssertTrue(reconciler.firstMissingAt.isEmpty)
    }

    func testConfirmedMissingWaitsForGraceAndRecoversBeforeRemoval() {
        let a = app("a", path: "/Applications/A.app")
        var reconciler = LayoutReconciler()
        let start = Date(timeIntervalSince1970: 100)
        let empty = ApplicationScanResult(apps: [:], successfulSourcePaths: ["/Applications"])
        let first = reconciler.reconcile(groups: [group("g", [a])], hidden: [], scan: empty, capacity: 35, now: start)
        XCTAssertEqual(first.groups.count, 1)
        XCTAssertEqual(first.groups.first?.apps.first?.isSourceUnavailable, true)
        let fresh = ApplicationScanResult(apps: [a.id: a], successfulSourcePaths: ["/Applications"])
        let recovered = reconciler.reconcile(groups: first.groups, hidden: [], scan: fresh, capacity: 35, now: start.addingTimeInterval(29))
        XCTAssertEqual(recovered.groups.first?.apps.first?.isSourceUnavailable, false)
        XCTAssertTrue(reconciler.firstMissingAt.isEmpty)
        let missingAgain = reconciler.reconcile(groups: recovered.groups, hidden: [], scan: empty, capacity: 35, now: start.addingTimeInterval(40))
        let removed = reconciler.reconcile(groups: missingAgain.groups, hidden: [], scan: empty, capacity: 35, now: start.addingTimeInterval(71))
        XCTAssertTrue(removed.groups.isEmpty)
    }

    func testUnavailableSourceResetsDeletionClock() {
        let a = app("a", path: "/Volumes/External/A.app")
        var reconciler = LayoutReconciler()
        let start = Date(timeIntervalSince1970: 100)
        let complete = ApplicationScanResult(apps: [:], successfulSourcePaths: ["/Volumes/External"])
        let first = reconciler.reconcile(groups: [group("g", [a])], hidden: [], scan: complete, capacity: 35, now: start)
        let offline = reconciler.reconcile(groups: first.groups, hidden: [], scan: .init(apps: [:], successfulSourcePaths: []), capacity: 35, now: start.addingTimeInterval(100))
        XCTAssertTrue(reconciler.firstMissingAt.isEmpty)
        let reconnected = reconciler.reconcile(groups: offline.groups, hidden: [], scan: complete, capacity: 35, now: start.addingTimeInterval(200))
        XCTAssertEqual(reconnected.groups.count, 1)
    }

    func testDuplicateBundleDoesNotStealOnlineCopyFromOfflineRecord() {
        let a = app("offline", path: "/Volumes/Offline/A.app")
        let b = app("online", path: "/Applications/B.app")
        for originals in [[group("a", [a]), group("b", [b], order: 1)], [group("b", [b]), group("a", [a], order: 1)]] {
            var reconciler = LayoutReconciler()
            let result = reconciler.reconcile(groups: originals, hidden: [], scan: .init(apps: [b.id: b], successfulSourcePaths: ["/Applications"]), capacity: 35)
            let apps = Dictionary(uniqueKeysWithValues: result.groups.flatMap(\.apps).map { ($0.id, $0) })
            XCTAssertEqual(apps[a.id]?.url, a.url)
            XCTAssertEqual(apps[a.id]?.isSourceUnavailable, true)
            XCTAssertEqual(apps[b.id]?.url, b.url)
            XCTAssertEqual(apps[b.id]?.isSourceUnavailable, false)
        }
    }

    func testNormalizerKeepsFolderAndSplitsOverflowInOrder() {
        let a = app("a", path: "/Applications/A.app")
        var groups = (0..<5).map { group("g\($0)", [app("a\($0)", path: "/Applications/A\($0).app")], order: $0) }
        groups[0] = group("folder", [a], folder: true)
        let result = LayoutNormalizer.normalize(groups, capacity: 2)
        XCTAssertEqual(result.map(\.page), [0, 0, 1, 1, 2])
        XCTAssertEqual(result.map(\.order), [0, 1, 0, 1, 0])
        XCTAssertEqual(result.first?.isFolder, true)
        XCTAssertEqual(result.first?.name, "folder")
    }

    func testStoreKeepsObjectIDsAcrossMovesHidingAndNoOpSave() throws {
        let context = try context()
        let a = app("a", path: "/Applications/A.app")
        let b = app("b", path: "/Applications/B.app")
        let source = AppSourceItem(id: UUID(), path: "/Applications", enabled: true, type: .system)
        try LayoutStore.apply(groups: [group("folder", [a, b], folder: true)], hidden: [], sources: [source], to: context)
        try context.save()
        let originals = try context.fetch(NSFetchRequest<AppEntity>(entityName: "AppEntity"))
        let ids = Dictionary(uniqueKeysWithValues: originals.map { ($0.id!, $0.objectID) })
        let folderID = try context.fetch(NSFetchRequest<GroupEntity>(entityName: "GroupEntity"))[0].objectID
        let sourceID = try context.fetch(NSFetchRequest<SourceEntity>(entityName: "SourceEntity"))[0].objectID
        let finalGroups = [group("folder", [b], folder: true)]
        try LayoutStore.apply(groups: finalGroups, hidden: [a], sources: [source], to: context)
        try context.save()
        let after = try context.fetch(NSFetchRequest<AppEntity>(entityName: "AppEntity"))
        XCTAssertEqual(after.count, 2)
        for entity in after { XCTAssertEqual(entity.objectID, ids[entity.id!]) }
        XCTAssertEqual(after.first { $0.id == a.id }?.group, nil)
        XCTAssertEqual(after.first { $0.id == a.id }?.hidden, true)
        let folder = try context.fetch(NSFetchRequest<GroupEntity>(entityName: "GroupEntity"))[0]
        XCTAssertEqual(folder.objectID, folderID)
        XCTAssertEqual(folder.isFolder, true)
        XCTAssertEqual((folder.apps?.firstObject as? AppEntity)?.id, b.id)
        XCTAssertEqual(try context.fetch(NSFetchRequest<SourceEntity>(entityName: "SourceEntity"))[0].objectID, sourceID)
        try LayoutStore.apply(groups: finalGroups, hidden: [a], sources: [source], to: context)
        XCTAssertEqual(context.hasChanges, false)
    }

    func testFailedStoreSaveRollsBackWholeLayoutAndSources() throws {
        let context = try context()
        let a = app("a", path: "/Applications/A.app")
        let source = AppSourceItem(id: UUID(), path: "/Applications", enabled: true, type: .system)
        try LayoutStore.apply(groups: [group("original", [a])], hidden: [], sources: [source], to: context)
        try context.save()
        let originalID = try context.fetch(NSFetchRequest<AppEntity>(entityName: "AppEntity"))[0].objectID
        try LayoutStore.apply(groups: [group("replacement", [app("b", path: "/Applications/B.app")])], hidden: [], sources: [], to: context)
        // Deliberately violate a required field only in the isolated context, to force save failure.
        let replacement = try context.fetch(NSFetchRequest<GroupEntity>(entityName: "GroupEntity"))[0]
        replacement.id = nil
        XCTAssertThrowsError(try context.save())
        context.rollback()
        let apps = try context.fetch(NSFetchRequest<AppEntity>(entityName: "AppEntity"))
        XCTAssertEqual(apps.map(\.id), [a.id])
        XCTAssertEqual(apps.first?.objectID, originalID)
        XCTAssertEqual(try context.fetch(NSFetchRequest<GroupEntity>(entityName: "GroupEntity")).map(\.id), ["original"])
        XCTAssertEqual(try context.fetch(NSFetchRequest<SourceEntity>(entityName: "SourceEntity")).map(\.id), [source.id])
        XCTAssertEqual(context.hasChanges, false)
    }

    func testScannerRescansUnavailableSourceAndKeepsDuplicateBundlePaths() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("External")
        let source = AppSourceItem(id: UUID(), path: sourceURL.path, enabled: true, type: .external)
        let first = ApplicationScanner.scan(sources: [source], allowlist: [])
        XCTAssertTrue(first.apps.isEmpty)
        XCTAssertTrue(first.successfulSourcePaths.isEmpty)
        let a = try writeApp(sourceURL, relativePath: "A.app", bundle: "test.same")
        let b = try writeApp(sourceURL, relativePath: "Tools/B.app", bundle: "test.same")
        let second = ApplicationScanner.scan(sources: [source], allowlist: [])
        XCTAssertEqual(Set(second.apps.values.map { $0.url.standardizedFileURL.path }), [a.standardizedFileURL.path, b.standardizedFileURL.path])
        XCTAssertEqual(Set(second.apps.values.map(\.bundleId)), ["test.same"])
        XCTAssertEqual(second.successfulSourcePaths, [sourceURL.standardizedFileURL.path])
        var disabled = source; disabled.enabled = false
        let third = ApplicationScanner.scan(sources: [disabled], allowlist: [])
        XCTAssertTrue(third.apps.isEmpty)
        XCTAssertTrue(third.successfulSourcePaths.isEmpty)
    }

    func testScannerDoesNotDeleteKnownAppOutsideTraversalDepth() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let deepURL = try writeApp(root, relativePath: "Vendor/Tools/Deep.app", bundle: "test.deep")
        let source = AppSourceItem(id: UUID(), path: root.path, enabled: true, type: .external)
        let a = app("deep", path: deepURL.path, bundle: "test.deep")
        let scan = ApplicationScanner.scan(sources: [source], allowlist: [])
        XCTAssertEqual(scan.apps.values.first?.url.standardizedFileURL.path, deepURL.standardizedFileURL.path)
        var reconciler = LayoutReconciler()
        let start = Date(timeIntervalSince1970: 100)
        let first = reconciler.reconcile(groups: [group("g", [a])], hidden: [], scan: scan, capacity: 35, now: start)
        let later = reconciler.reconcile(groups: first.groups, hidden: [], scan: scan, capacity: 35, now: start.addingTimeInterval(100))
        XCTAssertEqual(later.groups.first?.apps.first?.id, a.id)
    }
}
