import Foundation
import SQLite3

struct SystemLaunchpadImportResult {
    let groups: [LaunchpadGroup]
    let unresolvedBundleIDs: [String]
    var appCount: Int { groups.reduce(0) { $0 + $1.apps.count } }
    var folderCount: Int { groups.filter(\.isFolder).count }
}

enum SystemLaunchpadImportError: LocalizedError {
    case unreadable(String)
    case invalidHierarchy(String)
    case noApplications

    var errorDescription: String? {
        switch self {
        case .unreadable(let reason): return "无法读取系统启动台数据库：\(reason)"
        case .invalidHierarchy(let reason): return "无法恢复系统启动台布局：\(reason)"
        case .noApplications: return "系统启动台数据库中没有可恢复的已安装应用。"
        }
    }
}

/// Read-only adapter for the classic Dock items/groups/apps schema.
/// LaunchOS 2.4.1 (505), arm64: 0x1000abd1c maps raw types 1/2/3 to enum 0/1/2;
/// 0x1000a73b0 selects enum 2 with parent_id == 1 as top-level pages;
/// 0x1000a7764 handles enum 1 as folders and 0x1000a7658 handles other types as apps.
/// We support the classic root=1/folder=2/page=3/app=4 schema and fail closed on others.
/// Evidence: ev_156393804ff0d09bdf003d9b87f8da35ca240e4ff28fa59a3ea9d430c1b17d12.
enum SystemLaunchpadImporter {
    private static let rootType = 1
    private static let folderType = 2
    private static let pageType = 3
    private static let appType = 4
    private struct Item {
        let id: Int64
        let uuid: String
        let type: Int
        let parent: Int64
        let order: Int64
    }

    static func load(from url: URL, availableApps: [LaunchpadApp]) throws -> SystemLaunchpadImportResult {
        guard url.isFileURL else { throw SystemLaunchpadImportError.unreadable("路径不是本地文件。") }
        var db: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK, let connection = db else {
            let reason = db.map { String(cString: sqlite3_errmsg($0)) } ?? "打开失败。"
            if let db { sqlite3_close(db) }
            throw SystemLaunchpadImportError.unreadable(reason)
        }
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 1_000)
        // One SQLite read transaction gives all three tables the same snapshot, including WAL.
        guard sqlite3_exec(connection, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw SystemLaunchpadImportError.unreadable(String(cString: sqlite3_errmsg(connection)))
        }
        defer { sqlite3_exec(connection, "ROLLBACK", nil, nil, nil) }

        func text(_ statement: OpaquePointer, _ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }
        func query(_ sql: String, consume: (OpaquePointer) throws -> Void) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                if let statement { sqlite3_finalize(statement) }
                throw SystemLaunchpadImportError.unreadable(String(cString: sqlite3_errmsg(connection)))
            }
            defer { sqlite3_finalize(statement) }
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else {
                    throw SystemLaunchpadImportError.unreadable(String(cString: sqlite3_errmsg(connection)))
                }
                try consume(statement)
            }
        }

        var items: [Int64: Item] = [:]
        try query("SELECT rowid, uuid, flags, type, parent_id, ordering FROM items ORDER BY parent_id, ordering, rowid") { statement in
            let id = sqlite3_column_int64(statement, 0)
            let item = Item(id: id, uuid: text(statement, 1), type: Int(sqlite3_column_int(statement, 3)),
                            parent: sqlite3_column_int64(statement, 4), order: sqlite3_column_int64(statement, 5))
            guard items[id] == nil, item.order >= 0, (1...4).contains(item.type) else {
                throw SystemLaunchpadImportError.invalidHierarchy("条目类型、标识或顺序无效。")
            }
            items[id] = item
        }
        var groupTitles: [Int64: String] = [:]
        try query("SELECT item_id, title FROM groups") { statement in
            let id = sqlite3_column_int64(statement, 0)
            guard groupTitles[id] == nil else { throw SystemLaunchpadImportError.invalidHierarchy("分组记录重复。") }
            groupTitles[id] = text(statement, 1)
        }
        var appRecords: [Int64: (title: String, bundleID: String)] = [:]
        try query("SELECT item_id, title, bundleid FROM apps") { statement in
            let id = sqlite3_column_int64(statement, 0)
            guard appRecords[id] == nil, items[id]?.type == appType else {
                throw SystemLaunchpadImportError.invalidHierarchy("应用记录重复或缺少对应条目。")
            }
            appRecords[id] = (text(statement, 1), text(statement, 2))
        }
        guard !appRecords.isEmpty else { throw SystemLaunchpadImportError.noApplications }

        // Validate even branches with no resolvable applications before constructing a replacement.
        for item in items.values {
            var seen = Set<Int64>()
            var cursor: Item? = item
            while let current = cursor {
                guard seen.insert(current.id).inserted else {
                    throw SystemLaunchpadImportError.invalidHierarchy("检测到循环父子关系。")
                }
                guard seen.count <= 64 else {
                    throw SystemLaunchpadImportError.invalidHierarchy("目录层级过深，不属于支持的启动台布局。")
                }
                if current.parent == 0 { break }
                guard let parent = items[current.parent] else {
                    throw SystemLaunchpadImportError.invalidHierarchy("条目引用了不存在的父级。")
                }
                cursor = parent
            }
        }
        let children = Dictionary(grouping: items.values, by: \.parent).mapValues {
            $0.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
        }
        let roots = items.values.filter { $0.type == rootType && $0.parent == 0 }
        guard roots.count == 1, let root = roots.first else {
            throw SystemLaunchpadImportError.invalidHierarchy("不支持缺失或多个根节点的布局。")
        }
        let pages = children[root.id] ?? []
        guard !pages.isEmpty, pages.allSatisfy({ $0.type == pageType }) else {
            throw SystemLaunchpadImportError.invalidHierarchy("根节点下的页面结构不受支持。")
        }

        let availableByBundle = Dictionary(grouping: availableApps.filter { !$0.bundleId.isEmpty }, by: \.bundleId)
        var unresolved = Set<String>()
        var claimedAppIDs = Set<String>()
        var visitedAppRows = Set<Int64>()
        func resolveApp(_ item: Item) throws -> LaunchpadApp? {
            guard let record = appRecords[item.id] else {
                throw SystemLaunchpadImportError.invalidHierarchy("应用条目缺少元数据。")
            }
            visitedAppRows.insert(item.id)
            guard var app = availableByBundle[record.bundleID]?.sorted(by: {
                $0.url.standardizedFileURL.path < $1.url.standardizedFileURL.path
            }).first else {
                unresolved.insert(record.bundleID.isEmpty ? "item:\(item.id)" : record.bundleID)
                return nil
            }
            guard claimedAppIDs.insert(app.id).inserted else {
                throw SystemLaunchpadImportError.invalidHierarchy("同一应用在布局中出现多次。")
            }
            if !record.title.isEmpty { app.name = record.title }
            app.hidden = false
            return app
        }
        func collectFolderApps(_ parent: Item) throws -> [LaunchpadApp] {
            var apps: [LaunchpadApp] = []
            for child in children[parent.id] ?? [] {
                if child.type == appType {
                    if var app = try resolveApp(child) { app.order = apps.count; apps.append(app) }
                } else if child.type == pageType {
                    // A folder may contain internal pages. Flatten those pages in their stored order.
                    for var app in try collectFolderApps(child) { app.order = apps.count; apps.append(app) }
                } else {
                    throw SystemLaunchpadImportError.invalidHierarchy("不支持文件夹内的嵌套文件夹。")
                }
            }
            return apps
        }
        var groups: [LaunchpadGroup] = []
        for (pageIndex, page) in pages.enumerated() {
            var groupOrder = 0
            for item in children[page.id] ?? [] {
                let apps: [LaunchpadApp]
                let isFolder = item.type == folderType
                if item.type == appType {
                    if var app = try resolveApp(item) { app.order = 0; apps = [app] }
                    else { apps = [] }
                } else if isFolder {
                    apps = try collectFolderApps(item)
                } else {
                    throw SystemLaunchpadImportError.invalidHierarchy("页面包含不支持的条目类型。")
                }
                guard !apps.isEmpty else { continue }
                let name = isFolder ? (groupTitles[item.id] ?? "文件夹") : apps[0].displayName
                // rowid is stable within this database and cannot collide even if uuid is duplicated.
                groups.append(LaunchpadGroup(id: "system-launchpad-\(item.id)", name: name,
                                             isFolder: isFolder, page: pageIndex, order: groupOrder, apps: apps))
                groupOrder += 1
            }
        }
        guard visitedAppRows == Set(appRecords.keys) else {
            throw SystemLaunchpadImportError.invalidHierarchy("部分应用未连接到可识别的页面。")
        }
        guard !groups.isEmpty else { throw SystemLaunchpadImportError.noApplications }
        return SystemLaunchpadImportResult(groups: groups, unresolvedBundleIDs: unresolved.sorted())
    }
}
