import Foundation

/// Validated in memory before preferences, sources, or the persistent layout are changed.
struct ValidatedBackup {
    let columns: Int
    let rows: Int
    let browsingStyle: BrowsingStyle
    let groups: [LaunchpadGroup]
    let hiddenApps: [LaunchpadApp]
    let sources: [AppSourceItem]
}

enum BackupValidationError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let reason): return "无法导入备份：\(reason)"
        }
    }
}

enum BackupValidator {
    // The file format stores counts, not an IconGridPreset. Preserve compatible custom grids.
    static let supportedGridDimension = 1...20

    static func validate(_ document: LaunchOSBackupDocument) throws -> ValidatedBackup {
        func require(_ condition: Bool, _ reason: String) throws {
            guard condition else { throw BackupValidationError.invalid(reason) }
        }
        try BackupCodec.validateFormat(document)
        let payload = document.data
        try require(supportedGridDimension.contains(payload.setting.columns)
                    && supportedGridDimension.contains(payload.setting.rows), "网格行列数必须在 1 至 20 之间。")
        guard let style = BrowsingStyle(rawValue: payload.setting.browsingStyle) else {
            throw BackupValidationError.invalid("不支持的浏览模式。")
        }
        // Metadata.version is the producer application's version, not a schema version.
        try require(!document.metadata.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "缺少备份版本信息。")

        var groupIDs = Set<String>()
        var occupiedSlots = Set<String>()
        for group in payload.groups {
            try require(!group.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && groupIDs.insert(group.id).inserted, "文件夹或分组标识为空或重复。")
            try require(group.page >= 0 && group.order >= 0, "页面和分组顺序不能为负数。")
            try require(occupiedSlots.insert("\(group.page):\(group.order)").inserted,
                        "同一页面存在重复的分组位置。")
        }

        var appIDs = Set<String>()
        var appOrders: [String: Set<Int>] = [:]
        var appsByGroup: [String: [LaunchpadApp]] = [:]
        var hiddenApps: [LaunchpadApp] = []
        for record in payload.apps {
            try require(!record.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && appIDs.insert(record.id).inserted, "应用标识为空或重复。")
            try require(record.order >= 0, "应用顺序不能为负数。")
            if !record.hidden {
                try require(groupIDs.contains(record.groupId), "应用引用了不存在的分组。")
                try require(appOrders[record.groupId, default: []].insert(record.order).inserted,
                            "同一分组存在重复的应用位置。")
            } else if !record.groupId.isEmpty {
                try require(groupIDs.contains(record.groupId), "隐藏应用引用了不存在的分组。")
            }
            let url = try localFileURL(record.url)
            let app = LaunchpadApp(
                id: record.id, name: record.name, defaultName: record.bundleName, alias: record.alias,
                bundleId: record.bundleId, bundleName: record.bundleName, url: url,
                category: record.category, version: record.version, build: record.build,
                order: record.order, hidden: record.hidden, addedDate: .distantPast,
                lastOpenedDate: .distantPast, isSourceUnavailable: false
            )
            if record.hidden { hiddenApps.append(app) }
            else { appsByGroup[record.groupId, default: []].append(app) }
        }

        let groups = try payload.groups.sorted {
            ($0.page, $0.order) < ($1.page, $1.order)
        }.map { record -> LaunchpadGroup in
            let apps = (appsByGroup[record.id] ?? []).sorted { $0.order < $1.order }
            try require(!apps.isEmpty, "文件夹或分组必须至少包含一个可见应用。")
            try require(record.isFolder || apps.count == 1, "非文件夹分组必须恰好包含一个应用。")
            return LaunchpadGroup(id: record.id, name: record.name, isFolder: record.isFolder,
                                  page: record.page, order: record.order, apps: apps)
        }

        var sourceIDs = Set<UUID>()
        var sourcePaths = Set<String>()
        let sources = try payload.sources.map { source -> AppSourceItem in
            try require(sourceIDs.insert(source.id).inserted, "应用来源标识重复。")
            try require(source.path.hasPrefix("/") && !source.path.contains("\0"), "应用来源必须是本地绝对路径。")
            let path = URL(fileURLWithPath: source.path).standardizedFileURL.path
            try require(sourcePaths.insert(path).inserted, "应用来源路径重复。")
            guard let type = AppSourceType(rawValue: source.type) else {
                throw BackupValidationError.invalid("不支持的应用来源类型。")
            }
            return AppSourceItem(id: source.id, path: path, enabled: source.enabled, type: type)
        }
        return ValidatedBackup(columns: payload.setting.columns, rows: payload.setting.rows,
                               browsingStyle: style, groups: groups, hiddenApps: hiddenApps, sources: sources)
    }

    private static func localFileURL(_ string: String) throws -> URL {
        guard !string.contains("\0") else { throw BackupValidationError.invalid("应用路径包含非法字符。") }
        // Older files can contain an absolute path instead of a file: URL.
        if string.hasPrefix("/") { return URL(fileURLWithPath: string).standardizedFileURL }
        guard let url = URL(string: string), url.isFileURL, url.path.hasPrefix("/"),
              url.host == nil || url.host == "" || url.host == "localhost",
              url.query == nil, url.fragment == nil, !url.path.contains("\0") else {
            throw BackupValidationError.invalid("应用地址必须是本地文件路径，不能是网络地址。")
        }
        return url.standardizedFileURL
    }
}
