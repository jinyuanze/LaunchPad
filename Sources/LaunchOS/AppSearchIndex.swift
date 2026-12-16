import Foundation

/// Immutable normalized fields cached by content, so aliases and renames invalidate naturally.
final class AppSearchFields: NSObject {
    let name: String
    let defaultName: String
    let bundleName: String
    let bundleID: String
    let words: [String]
    let initials: String
    let capitals: String
    let latin: String
    let latinInitials: String
    init(app: LaunchpadApp) {
        name = SearchQuery.normalize(app.displayName)
        defaultName = SearchQuery.normalize(app.defaultName)
        bundleName = SearchQuery.normalize(app.bundleName)
        bundleID = app.bundleId.lowercased()
        words = name.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        initials = words.compactMap { $0.first.map(String.init) }.joined()
        capitals = app.displayName.filter(\.isUppercase).lowercased()
        let mutable = NSMutableString(string: app.displayName) as CFMutableString
        if CFStringTransform(mutable, nil, kCFStringTransformToLatin, false),
           CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false) {
            let transformed = (mutable as String).lowercased()
            latin = transformed.replacingOccurrences(of: " ", with: "")
            latinInitials = transformed.split(separator: " ").compactMap { $0.first.map(String.init) }.joined()
        } else { latin = ""; latinInitials = "" }
    }
    func score(_ q: String) -> Int {
        guard !q.isEmpty else { return 0 }
        if name == q || defaultName == q { return 1000 }
        if name.hasPrefix(q) || defaultName.hasPrefix(q) { return 800 }
        if words.contains(where: { $0.hasPrefix(q) }) { return 700 }
        if initials == q { return 650 }
        if initials.hasPrefix(q) { return 600 }
        if capitals == q { return 550 }
        if capitals.hasPrefix(q) { return 500 }
        if latin == q { return 450 }
        if latin.hasPrefix(q) { return 400 }
        if latinInitials == q { return 350 }
        if latinInitials.hasPrefix(q) { return 300 }
        if latin.contains(q) { return 250 }
        if latinInitials.contains(q) { return 200 }
        if name.contains(q) || defaultName.contains(q) { return 150 }
        if bundleName.contains(q) { return 100 }
        if bundleID.contains(q) { return 50 }
        return 0
    }
}

enum AppSearchIndex {
    private static let cache: NSCache<NSString, AppSearchFields> = {
        let cache = NSCache<NSString, AppSearchFields>()
        cache.countLimit = 2000
        return cache
    }()
    static func score(_ app: LaunchpadApp, query: String) -> Int {
        let q = SearchQuery.normalize(query)
        return score(app, normalizedQuery: q)
    }

    private static func score(_ app: LaunchpadApp, normalizedQuery q: String) -> Int {
        guard !q.isEmpty else { return 0 }
        let key = [app.displayName, app.defaultName, app.bundleName, app.bundleId]
            .map { "\($0.utf8.count):\($0)" }.joined() as NSString
        let fields: AppSearchFields
        if let existing = cache.object(forKey: key) { fields = existing }
        else { fields = AppSearchFields(app: app); cache.setObject(fields, forKey: key) }
        return fields.score(q)
    }

    static func ranked(_ apps: [LaunchpadApp], query: String) -> [LaunchpadApp] {
        let q = SearchQuery.normalize(query)
        guard !q.isEmpty else { return [] }
        var seen = Set<String>()
        let scored = apps.enumerated().compactMap { index, app -> (Int, Int, LaunchpadApp)? in
            guard seen.insert(app.id).inserted else { return nil }
            let value = score(app, normalizedQuery: q)
            return value > 0 ? (value, index, app) : nil
        }
        return scored.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }.map { $0.2 }
    }
}
