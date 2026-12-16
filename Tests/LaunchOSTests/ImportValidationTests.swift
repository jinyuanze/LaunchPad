import XCTest
import SQLite3
@testable import LaunchOS

final class ImportValidationTests: XCTestCase {
    private func backup() -> LaunchOSBackupDocument {
        LaunchOSBackupDocument(
            metadata: .init(version: "2.4.1", buildVersion: "505", exportDate: Date(timeIntervalSince1970: 0)),
            data: .init(
                setting: .init(columns: 7, rows: 5, browsingStyle: "paged"),
                apps: [
                    .init(id: "app-a", groupId: "folder", bundleId: "test.a", bundleName: "A", version: "1",
                          build: "1", name: "A", order: 0, url: "file:///Volumes/Offline/A.app", alias: "工作",
                          category: "", hidden: false),
                    .init(id: "hidden", groupId: "", bundleId: "test.hidden", bundleName: "Hidden", version: "1",
                          build: "1", name: "Hidden", order: 0, url: "/Volumes/Offline/Hidden.app", alias: nil,
                          category: "", hidden: true)
                ],
                groups: [.init(id: "folder", name: "单项文件夹", order: 0, isFolder: true, page: 2)],
                sources: [.init(id: UUID(uuidString: "CC58075E-B464-45B9-AD3C-E89D601490AE")!,
                                path: "/Volumes/Offline", type: 2, enabled: false)]
            )
        )
    }

    func testValidBackupPreservesSourcesHiddenAliasAndSingleAppFolder() throws {
        let input = backup()
        let encoded = try JSONEncoder().encode(input)
        let decoded = try JSONDecoder().decode(LaunchOSBackupDocument.self, from: encoded)
        let result = try BackupValidator.validate(decoded)
        XCTAssertEqual(result.columns, 7)
        XCTAssertEqual(result.rows, 5)
        XCTAssertEqual(result.sources.first?.path, "/Volumes/Offline")
        XCTAssertEqual(result.sources.first?.enabled, false)
        XCTAssertEqual(result.sources.first?.type, .external)
        XCTAssertEqual(result.groups.first?.page, 2)
        XCTAssertEqual(result.groups.first?.isFolder, true)
        XCTAssertEqual(result.groups.first?.apps.first?.alias, "工作")
        XCTAssertEqual(result.hiddenApps.first?.id, "hidden")
        XCTAssertEqual(result.hiddenApps.first?.url.path, "/Volumes/Offline/Hidden.app")
    }

    func testEmptyFolderIsRejectedInsteadOfSilentlyLostOnReload() {
        var input = backup()
        input.data.apps.removeAll { !$0.hidden }
        XCTAssertThrowsError(try BackupValidator.validate(input))
    }

    func testInvalidGridBoundariesAreRejectedBeforeMultiplication() {
        for dimension in [Int.min, -1, 0, 21, Int.max] {
            var input = backup()
            input.data.setting.columns = dimension
            XCTAssertThrowsError(try BackupValidator.validate(input))
            input = backup()
            input.data.setting.rows = dimension
            XCTAssertThrowsError(try BackupValidator.validate(input))
        }
    }

    func testRejectsDuplicateIDsOrDanglingGroup() {
        var input = backup()
        input.data.apps.append(input.data.apps[0])
        XCTAssertThrowsError(try BackupValidator.validate(input))
        input = backup()
        input.data.groups.append(input.data.groups[0])
        XCTAssertThrowsError(try BackupValidator.validate(input))
        input = backup()
        input.data.apps[0].groupId = "missing"
        XCTAssertThrowsError(try BackupValidator.validate(input))
    }

    func testRejectsRemoteAndRelativeApplicationURLs() {
        for path in ["https://example.com/A.app", "A.app", "file://remote-host/Applications/A.app", "file:///A.app?x=1"] {
            var input = backup()
            input.data.apps[0].url = path
            XCTAssertThrowsError(try BackupValidator.validate(input), path)
        }
    }

    func testRejectsDuplicateSourcePathsAndUnknownSourceTypes() {
        var input = backup()
        var source = input.data.sources[0]
        source.id = UUID()
        source.path = "/Volumes/Offline/../Offline"
        input.data.sources.append(source)
        XCTAssertThrowsError(try BackupValidator.validate(input))
        input = backup()
        input.data.sources[0].type = 99
        XCTAssertThrowsError(try BackupValidator.validate(input))
    }

    func testRejectsAmbiguousOrderAndNonFolderWithMultipleApps() {
        var input = backup()
        var app = input.data.apps[0]
        app.id = "app-b"
        input.data.apps.append(app)
        XCTAssertThrowsError(try BackupValidator.validate(input))
        input.data.apps[2].order = 1
        input.data.groups[0].isFolder = false
        XCTAssertThrowsError(try BackupValidator.validate(input))
    }

    func testUnknownBrowsingStyleDoesNotFallBackSilently() {
        var input = backup()
        input.data.setting.browsingStyle = "unsupported"
        XCTAssertThrowsError(try BackupValidator.validate(input))
    }

    private func app(_ name: String) -> LaunchpadApp {
        LaunchpadApp(id: "test.\(name)", name: name, defaultName: name, alias: nil,
                     bundleId: "test.\(name)", bundleName: name, url: URL(fileURLWithPath: "/tmp/\(name).app"),
                     category: "", version: "1", build: "1", order: 0, hidden: false,
                     addedDate: .distantPast, lastOpenedDate: .distantPast, isSourceUnavailable: false)
    }

    private func withDatabase(_ sql: String, body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fixture.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        guard let db else { throw SystemLaunchpadImportError.unreadable("fixture") }
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        let message = String(cString: sqlite3_errmsg(db))
        sqlite3_close(db)
        XCTAssertEqual(status, SQLITE_OK, message)
        try body(url)
    }

    private var schema: String {
        """
        CREATE TABLE items (uuid TEXT, flags INTEGER, type INTEGER, parent_id INTEGER, ordering INTEGER);
        CREATE TABLE groups (item_id INTEGER, title TEXT);
        CREATE TABLE apps (item_id INTEGER, title TEXT, bundleid TEXT);
        INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES (1,'root',0,1,0,0);
        """
    }

    func testSystemImportRestoresTwoPagesFoldersAndStoredOrderWithoutWriting() throws {
        try withDatabase(schema + """
        INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES
            (10,'p2',0,3,1,1),(11,'p1',0,3,1,0),
            (20,'folder-z',0,2,11,0),(21,'a',0,4,11,1),
            (22,'z',0,4,20,1),(23,'b',0,4,20,0),
            (24,'folder-single',0,2,10,0),(25,'c',0,4,24,0);
        INSERT INTO groups VALUES (20,'工具'),(24,'保留单项文件夹');
        INSERT INTO apps VALUES (21,'A','test.A'),(22,'Z','test.Z'),(23,'B','test.B'),(25,'C','test.C');
        """) { url in
            let original = try Data(contentsOf: url)
            let result = try SystemLaunchpadImporter.load(from: url, availableApps: [app("A"), app("B"), app("C"), app("Z")])
            XCTAssertEqual(result.groups.map(\.page), [0, 0, 1])
            XCTAssertEqual(result.groups.map(\.order), [0, 1, 0])
            XCTAssertEqual(result.groups.map(\.name), ["工具", "A", "保留单项文件夹"])
            XCTAssertEqual(result.groups[0].apps.map(\.name), ["B", "Z"])
            XCTAssertTrue(result.groups[2].isFolder)
            XCTAssertEqual(result.appCount, 4)
            XCTAssertEqual(result.folderCount, 2)
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testSystemImportFlattensInternalFolderPagesInOrder() throws {
        try withDatabase(schema + """
        INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES
            (10,'page',0,3,1,0),(20,'folder',0,2,10,0),
            (30,'fp2',0,3,20,1),(31,'fp1',0,3,20,0),
            (40,'a',0,4,30,0),(41,'b',0,4,31,0);
        INSERT INTO groups VALUES (20,'Folder');
        INSERT INTO apps VALUES (40,'A','test.A'),(41,'B','test.B');
        """) { url in
            let result = try SystemLaunchpadImporter.load(from: url, availableApps: [app("A"), app("B")])
            XCTAssertEqual(result.groups[0].apps.map(\.name), ["B", "A"])
            XCTAssertEqual(result.groups[0].apps.map(\.order), [0, 1])
        }
    }

    func testSystemImportReportsUnresolvedAppsRatherThanClaimingTheyWereImported() throws {
        try withDatabase(schema + """
        INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES
            (10,'page',0,3,1,0),(20,'a',0,4,10,0),(21,'missing',0,4,10,1);
        INSERT INTO apps VALUES (20,'A','test.A'),(21,'Missing','test.missing');
        """) { url in
            let result = try SystemLaunchpadImporter.load(from: url, availableApps: [app("A")])
            XCTAssertEqual(result.appCount, 1)
            XCTAssertEqual(result.unresolvedBundleIDs, ["test.missing"])
            XCTAssertThrowsError(try SystemLaunchpadImporter.load(from: url, availableApps: []))
        }
    }

    func testSystemImportRejectsMissingTablesEmptyDatabaseAndOrphans() throws {
        try withDatabase("CREATE TABLE unrelated(id INTEGER);") { url in
            XCTAssertThrowsError(try SystemLaunchpadImporter.load(from: url, availableApps: [app("A")]))
        }
        try withDatabase(schema) { url in
            XCTAssertThrowsError(try SystemLaunchpadImporter.load(from: url, availableApps: [app("A")]))
        }
        try withDatabase(schema + """
        INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES (20,'a',0,4,999,0);
        INSERT INTO apps VALUES (20,'A','test.A');
        """) { url in
            XCTAssertThrowsError(try SystemLaunchpadImporter.load(from: url, availableApps: [app("A")]))
        }
    }

    func testSystemImportRejectsCyclesAndDuplicateAppPlacement() throws {
        try withDatabase(schema + """
        INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES
            (10,'page',0,3,11,0),(11,'folder',0,2,10,0),(20,'a',0,4,10,0);
        INSERT INTO apps VALUES (20,'A','test.A');
        """) { url in
            XCTAssertThrowsError(try SystemLaunchpadImporter.load(from: url, availableApps: [app("A")]))
        }
        try withDatabase(schema + """
        INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES
            (10,'page',0,3,1,0),(20,'a1',0,4,10,0),(21,'a2',0,4,10,1);
        INSERT INTO apps VALUES (20,'A','test.A'),(21,'A','test.A');
        """) { url in
            XCTAssertThrowsError(try SystemLaunchpadImporter.load(from: url, availableApps: [app("A")]))
        }
    }

    func testSystemImportRejectsUnreasonablyDeepHierarchy() throws {
        var sql = schema
        for id in 2...70 {
            sql += "INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES (\(id),'p\(id)',0,3,\(id - 1),0);"
        }
        sql += "INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES (71,'a',0,4,70,0);"
        sql += "INSERT INTO apps VALUES (71,'A','test.A');"
        try withDatabase(sql) { url in
            XCTAssertThrowsError(try SystemLaunchpadImporter.load(from: url, availableApps: [app("A")]))
        }
    }
}
