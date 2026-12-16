import Foundation
import SQLite3

struct DatabaseLayoutImport {
    let groups: [LaunchpadGroup]
    let hidden: [LaunchpadApp]
    var unresolvedCount: Int = 0
}

enum DatabaseImportError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let reason): return "无法导入布局：\(reason)" }
    }
}

/// Known layout schema only. Source/settings schema is not inferred from private user data.
enum OriginalDatabaseImporter {
    static func load(from url: URL) throws -> DatabaseLayoutImport {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            throw DatabaseImportError.invalid("无法打开数据库。")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw DatabaseImportError.invalid("无法建立一致读取快照。")
        }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        func checkDone() throws {
            guard sqlite3_errcode(db) == SQLITE_DONE || sqlite3_errcode(db) == SQLITE_OK else {
                throw DatabaseImportError.invalid(String(cString: sqlite3_errmsg(db)))
            }
        }

        struct RawGroup {
            var pk: Int
            var id: String
            var name: String
            var isFolder: Bool
            var page: Int
            var order: Int
        }

        var rawGroups: [Int: RawGroup] = [:]
        var gStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT Z_PK, ZID, ZNAME, ZISFOLDER, ZPAGE, ZORDER FROM ZGROUPENTITY ORDER BY ZPAGE, ZORDER", -1, &gStmt, nil) == SQLITE_OK {
            while sqlite3_step(gStmt) == SQLITE_ROW {
                let pk = Int(sqlite3_column_int64(gStmt, 0))
                let zid = sqlite3_column_text(gStmt, 1).map { String(cString: $0) } ?? ""
                let zname = sqlite3_column_text(gStmt, 2).map { String(cString: $0) } ?? "Folder"
                let isFolder = sqlite3_column_int(gStmt, 3) != 0
                let page = Int(sqlite3_column_int64(gStmt, 4))
                let order = Int(sqlite3_column_int64(gStmt, 5))
                guard rawGroups[pk] == nil else { throw DatabaseImportError.invalid("重复分组。") }
                rawGroups[pk] = RawGroup(pk: pk, id: zid, name: zname, isFolder: isFolder, page: page, order: order)
            }
        }
        else { throw DatabaseImportError.invalid(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(gStmt) }
        try checkDone()

        guard !rawGroups.isEmpty else { throw DatabaseImportError.invalid("没有可恢复的分组。") }

        var appsByGroupPK: [Int: [LaunchpadApp]] = [:]
        var importedHidden: [LaunchpadApp] = []
        var aStmt: OpaquePointer?
        let appQuery = "SELECT ZID, ZNAME, ZBUNDLENAME, ZALIAS, ZBUNDLEID, ZURL, ZCATEGORY, ZVERSION, ZBUILD, ZORDER, ZHIDDEN, ZGROUP FROM ZAPPENTITY ORDER BY ZGROUP, ZORDER"
        if sqlite3_prepare_v2(db, appQuery, -1, &aStmt, nil) == SQLITE_OK {
            while sqlite3_step(aStmt) == SQLITE_ROW {
                let zid = sqlite3_column_text(aStmt, 0).map { String(cString: $0) } ?? ""
                let zname = sqlite3_column_text(aStmt, 1).map { String(cString: $0) } ?? ""
                let zbundleName = sqlite3_column_text(aStmt, 2).map { String(cString: $0) } ?? zname
                let zalias = sqlite3_column_text(aStmt, 3).map { String(cString: $0) }
                let zbundleId = sqlite3_column_text(aStmt, 4).map { String(cString: $0) } ?? ""
                let zurlStr = sqlite3_column_text(aStmt, 5).map { String(cString: $0) } ?? ""
                let zcat = sqlite3_column_text(aStmt, 6).map { String(cString: $0) } ?? ""
                let zver = sqlite3_column_text(aStmt, 7).map { String(cString: $0) } ?? ""
                let zbuild = sqlite3_column_text(aStmt, 8).map { String(cString: $0) } ?? ""
                let zorder = Int(sqlite3_column_int64(aStmt, 9))
                let zhidden = sqlite3_column_int(aStmt, 10) != 0
                let zgroup = Int(sqlite3_column_int64(aStmt, 11))

                let url = URL(string: zurlStr) ?? URL(fileURLWithPath: zurlStr)
                let app = LaunchpadApp(
                    id: zid,
                    name: zname,
                    defaultName: zbundleName,
                    alias: zalias,
                    bundleId: zbundleId,
                    bundleName: zbundleName,
                    url: url,
                    category: zcat,
                    version: zver,
                    build: zbuild,
                    order: zorder,
                    hidden: zhidden,
                    addedDate: .distantPast,
                    lastOpenedDate: .distantPast,
                    isSourceUnavailable: !FileManager.default.fileExists(atPath: url.path)
                )
                if zhidden {
                    importedHidden.append(app)
                } else {
                    guard rawGroups[zgroup] != nil else { throw DatabaseImportError.invalid("应用引用了不存在的分组。") }
                    appsByGroupPK[zgroup, default: []].append(app)
                }
            }
        }
        else { throw DatabaseImportError.invalid(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(aStmt) }
        try checkDone()

        var builtGroups: [LaunchpadGroup] = []
        for (_, rg) in rawGroups.sorted(by: { ($0.value.page, $0.value.order) < ($1.value.page, $1.value.order) }) {
            guard let apps = appsByGroupPK[rg.pk], !apps.isEmpty else {
                throw DatabaseImportError.invalid("存在空分组，未覆盖现有布局。")
            }
            do {
                builtGroups.append(
                    LaunchpadGroup(
                        id: rg.id,
                        name: rg.name,
                        isFolder: rg.isFolder,
                        page: rg.page,
                        order: rg.order,
                        apps: apps
                    )
                )
            }
        }


        let records = builtGroups.flatMap { group in group.apps.map { app in
            LaunchOSBackupDocument.AppRecord(id: app.id, groupId: group.id, bundleId: app.bundleId,
                bundleName: app.bundleName, version: app.version, build: app.build, name: app.name,
                order: app.order, url: app.url.absoluteString, alias: app.alias, category: app.category, hidden: false)
        }} + importedHidden.map { app in
            LaunchOSBackupDocument.AppRecord(id: app.id, groupId: "", bundleId: app.bundleId,
                bundleName: app.bundleName, version: app.version, build: app.build, name: app.name,
                order: app.order, url: app.url.absoluteString, alias: app.alias, category: app.category, hidden: true)
        }
        let document = LaunchOSBackupDocument(metadata: .init(version: "database-adapter", buildVersion: "1", exportDate: Date()),
            data: .init(setting: .init(columns: 20, rows: 20, browsingStyle: "paged"), apps: records,
                groups: builtGroups.map { .init(id: $0.id, name: $0.name, order: $0.order, isFolder: $0.isFolder, page: $0.page) }, sources: []))
        let validated = try BackupValidator.validate(document)
        func availability(_ original: LaunchpadApp) -> LaunchpadApp {
            var app = original
            app.isSourceUnavailable = !FileManager.default.fileExists(atPath: app.url.path)
            return app
        }
        let groups = validated.groups.map { original -> LaunchpadGroup in
            var group = original
            group.apps = group.apps.map(availability)
            return group
        }
        return DatabaseLayoutImport(groups: groups, hidden: validated.hiddenApps.map(availability))
    }
}
