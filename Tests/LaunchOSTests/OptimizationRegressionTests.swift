import XCTest
import Foundation
import CoreData
import SQLite3
@testable import LaunchOS

final class OptimizationRegressionTests: XCTestCase {
    private func document() -> LaunchOSBackupDocument {
        .init(metadata: .init(version: "replica-test", buildVersion: "1", exportDate: Date(timeIntervalSince1970: 0)),
              data: .init(setting: .init(columns: 7, rows: 5, browsingStyle: "paged"), apps: [], groups: [], sources: []))
    }

    func testBackupNewAndLegacyFormats() throws {
        let current = try BackupCodec.decode(BackupCodec.encode(document()))
        XCTAssertEqual(current.format, BackupCodec.format)
        XCTAssertEqual(current.schemaVersion, 1)
        XCTAssertEqual(current.metadata.version, "replica-test")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacy = try BackupCodec.decode(encoder.encode(document()))
        XCTAssertTrue(legacy.schemaVersion == nil)
        _ = try BackupValidator.validate(legacy)
    }

    func testBackupRejectsOpaqueTruncatedAndFutureFormats() throws {
        XCTAssertThrowsError(try BackupCodec.decode(Data([0, 1, 2, 3, 255])))
        XCTAssertThrowsError(try BackupCodec.decode(Data("{broken".utf8)))
        var doc = document()
        doc.format = BackupCodec.format
        doc.schemaVersion = 999
        XCTAssertThrowsError(try BackupValidator.validate(doc))
        doc.schemaVersion = 1
        doc.format = "other-producer"
        XCTAssertThrowsError(try BackupValidator.validate(doc))
    }

    private func database(_ extra: String = "") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("launchos-original-fixture-\(UUID()).sqlite")
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw DatabaseImportError.invalid("fixture") }
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE ZGROUPENTITY (Z_PK INTEGER PRIMARY KEY, ZID TEXT, ZNAME TEXT, ZISFOLDER INTEGER, ZPAGE INTEGER, ZORDER INTEGER);
        CREATE TABLE ZAPPENTITY (ZID TEXT, ZNAME TEXT, ZBUNDLENAME TEXT, ZALIAS TEXT, ZBUNDLEID TEXT, ZURL TEXT, ZCATEGORY TEXT, ZVERSION TEXT, ZBUILD TEXT, ZORDER INTEGER, ZHIDDEN INTEGER, ZGROUP INTEGER);
        INSERT INTO ZGROUPENTITY VALUES (1,'folder','Work',1,2,0);
        INSERT INTO ZAPPENTITY VALUES ('a','A','A','Alias','test.a','file:///fixture/A.app','','1','1',0,0,1);
        INSERT INTO ZAPPENTITY VALUES ('hidden','H','H',NULL,'test.h','file:///fixture/H.app','','1','1',0,1,NULL);
        \(extra)
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseImportError.invalid("fixture SQL") }
        return url
    }

    func testOriginalDatabasePreservesLayoutAndDoesNotWriteSource() throws {
        let url = try database()
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Data(contentsOf: url)
        let result = try OriginalDatabaseImporter.load(from: url)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].page, 2)
        XCTAssertEqual(result.groups[0].apps[0].alias, "Alias")
        XCTAssertEqual(result.hidden.map(\.id), ["hidden"])
        XCTAssertTrue(result.groups[0].apps[0].isSourceUnavailable)
        XCTAssertTrue(result.hidden[0].isSourceUnavailable)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testOriginalDatabaseRejectsMissingSchemaAndInvalidRelations() throws {
        for sql in ["DROP TABLE ZAPPENTITY;", "UPDATE ZAPPENTITY SET ZGROUP=77 WHERE ZHIDDEN=0;",
                    "UPDATE ZAPPENTITY SET ZURL='https://example.com/A.app';",
                    "INSERT INTO ZAPPENTITY SELECT * FROM ZAPPENTITY WHERE ZID='a';"] {
            let url = try database(sql)
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertThrowsError(try OriginalDatabaseImporter.load(from: url))
        }
    }

    @MainActor
    func testFailedImportCommitRollsBackPreviousLayout() throws {
        let url = try database()
        defer { try? FileManager.default.removeItem(at: url) }
        let imported = try OriginalDatabaseImporter.load(from: url)
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: PersistenceController.buildManagedObjectModel())
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try LayoutStore.commit(groups: imported.groups, hidden: imported.hidden, to: context)
        let original = try context.fetch(NSFetchRequest<GroupEntity>(entityName: "GroupEntity"))[0]
        let identity = original.objectID
        var replacement = imported.groups
        replacement[0].name = "Changed"
        XCTAssertThrowsError(try LayoutStore.commit(groups: replacement, hidden: [], to: context, save: {
            throw DatabaseImportError.invalid("injected disk failure")
        }))
        let reloaded = try context.fetch(NSFetchRequest<GroupEntity>(entityName: "GroupEntity"))[0]
        XCTAssertEqual(reloaded.name, "Work")
        XCTAssertEqual(reloaded.objectID, identity)
        XCTAssertEqual(try context.count(for: NSFetchRequest<AppEntity>(entityName: "AppEntity")), 2)
    }

    @MainActor
    func testSearchBurstDuplicateAndReturnFlush() async throws {
        var values: [String] = []
        let scheduler = SearchQueryScheduler(delay: 0.02) { values.append($0) }
        for value in ["t", "te", "tes", "test"] { scheduler.submit(value) }
        XCTAssertTrue(values.isEmpty)
        scheduler.flush()
        XCTAssertEqual(values, ["test"])
        scheduler.submit(" TEST ")
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(values, ["test"])
    }

    @MainActor
    func testSearchClearCancelsPendingAndApostrophesNormalize() async throws {
        var values: [String] = []
        let scheduler = SearchQueryScheduler(delay: 0.02) { values.append($0) }
        scheduler.submit("foo")
        scheduler.flush()
        scheduler.submit("bar")
        scheduler.submit("")
        XCTAssertEqual(values, ["foo", ""])
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(values, ["foo", ""])
        XCTAssertEqual(SearchQuery.normalize("  O’Rei'lly  "), "oreilly")
    }

    func testDragCancelRestoresValuesAndInvalidatesOldToken() throws {
        let url = try database()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try OriginalDatabaseImporter.load(from: url).groups
        var session = ReversibleSession<[LaunchpadGroup]>()
        session.begin(original)
        let token = session.generation
        var preview = original
        preview[0].apps.removeAll()
        preview = session.finish()!
        XCTAssertEqual(preview, original)
        XCTAssertTrue(session.generation != token)
        XCTAssertTrue(session.finish() == nil)
        session.begin(original)
        XCTAssertTrue(session.generation != token)
    }

    @MainActor
    func testBackgroundImportDoesNotBlockMainQueueAndCancelsOnce() async throws {
        let job = BackgroundImportJob<Int>()
        let gate = DispatchSemaphore(value: 0)
        var results: [String] = []
        job.start(work: { gate.wait(); return 1 }) { result in
            results.append((try? result.get()) == nil ? "cancelled" : "committed")
        }
        // A main-queue callback must run while the worker is held at the gate.
        var responsive = false
        DispatchQueue.main.async { responsive = true }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(responsive)
        job.cancel()
        XCTAssertEqual(results, ["cancelled"])
        gate.signal()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(results, ["cancelled"])
        job.start(work: { 2 }) { result in results.append("value-\((try? result.get()) ?? -1)") }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(results, ["cancelled", "value-2"])
    }

    @MainActor
    func testBackgroundImportRejectsDuplicateAndPropagatesFailure() async throws {
        let job = BackgroundImportJob<Int>()
        let gate = DispatchSemaphore(value: 0)
        var failed = 0
        job.start(work: { gate.wait(); throw DatabaseImportError.invalid("read failed") }) { result in
            if case .failure = result { failed += 1 }
        }
        job.start(work: { 2 }) { result in if case .failure = result { failed += 1 } }
        XCTAssertEqual(failed, 1)
        gate.signal()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(failed, 2)
    }
}
