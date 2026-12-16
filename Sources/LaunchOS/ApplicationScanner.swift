import Foundation
import CoreServices

struct ApplicationScanResult {
    var apps: [String: LaunchpadApp]
    var successfulSourcePaths: Set<String>
}

enum ApplicationScanner {
    static func scan(sources: [AppSourceItem], allowlist: Set<String>) -> ApplicationScanResult {
        let fm = FileManager.default
        var paths = Set<String>()
        var urls: [URL] = []
        var successful = Set<String>()
        for source in sources where source.enabled {
            let root = URL(fileURLWithPath: source.path).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  fm.isReadableFile(atPath: root.path) else { continue }
            var complete = true
            guard let enumerator = fm.enumerator(at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isApplicationKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in complete = false; return true }) else { continue }
            for case let url as URL in enumerator {
                if url.pathExtension.lowercased() == "app" {
                    if paths.insert(url.resolvingSymlinksInPath().path).inserted { urls.append(url) }
                    enumerator.skipDescendants()
                }
            }
            if complete { successful.insert(root.path) }
        }
        for path in allowlist.sorted() where fm.fileExists(atPath: path) {
            if paths.insert(path).inserted { urls.append(URL(fileURLWithPath: path)) }
        }
        var apps: [String: LaunchpadApp] = [:]
        for url in urls {
            let app = parseAppBundle(at: url)
            apps[app.id] = app
        }
        return ApplicationScanResult(apps: apps, successfulSourcePaths: successful)
    }

    static func parseAppBundle(at url: URL) -> LaunchpadApp {
        let bundle = Bundle(url: url)
        let info = bundle?.infoDictionary
        let bundleID = bundle?.bundleIdentifier ?? url.deletingPathExtension().lastPathComponent
        let bundleName = info?["CFBundleName"] as? String ?? url.deletingPathExtension().lastPathComponent
        let localizedName = FileManager.default.displayName(atPath: url.path)
            .replacingOccurrences(of: ".app", with: "", options: [.caseInsensitive, .anchored, .backwards])
        let name = bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String
            ?? bundle?.localizedInfoDictionary?["CFBundleName"] as? String
            ?? info?["CFBundleDisplayName"] as? String ?? localizedName
        var addedDate = Date.distantPast
        var lastOpenedDate = Date.distantPast
        if let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) {
            addedDate = MDItemCopyAttribute(item, kMDItemDateAdded) as? Date
                ?? MDItemCopyAttribute(item, kMDItemContentCreationDate) as? Date ?? .distantPast
            lastOpenedDate = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date ?? .distantPast
        }
        return LaunchpadApp(id: "\(bundleID)|\(url.path)", name: name, defaultName: name, alias: nil,
            bundleId: bundleID, bundleName: bundleName, url: url,
            category: info?["LSApplicationCategoryType"] as? String ?? "public.app-category.utilities",
            version: info?["CFBundleShortVersionString"] as? String ?? "1.0",
            build: info?["CFBundleVersion"] as? String ?? "1", order: 0, hidden: false,
            addedDate: addedDate, lastOpenedDate: lastOpenedDate, isSourceUnavailable: false)
    }
}
