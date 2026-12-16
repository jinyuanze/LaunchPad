import Foundation

struct LayoutReconciler {
    // A conservative reconstruction policy, not a recovered original constant.
    var removalGracePeriod: TimeInterval = 30
    private(set) var firstMissingAt: [String: Date] = [:]

    mutating func reconcile(groups: [LaunchpadGroup], hidden: [LaunchpadApp],
                            scan: ApplicationScanResult, capacity: Int, now: Date = Date())
        -> (groups: [LaunchpadGroup], hidden: [LaunchpadApp]) {
        var matched = Set<String>()
        let byBundle = Dictionary(grouping: scan.apps.values, by: \.bundleId)
        let byPath = Dictionary(grouping: scan.apps.values, by: { $0.url.standardizedFileURL.path })
        let existing = groups.flatMap(\.apps) + hidden
        let existingByBundle = Dictionary(grouping: existing, by: \.bundleId)
        // Exact matches belong to their current layout records, regardless of traversal order.
        let reserved = Set(existing.compactMap { app -> String? in
            if let exact = scan.apps[app.id] { return exact.id }
            let atPath = byPath[app.url.standardizedFileURL.path] ?? []
            return atPath.count == 1 ? atPath[0].id : nil
        })
        var stillMissing = Set<String>()
        func updated(_ original: LaunchpadApp) -> LaunchpadApp? {
            var app = original
            let path = app.url.standardizedFileURL.path
            let authoritative = scan.successfulSourcePaths.contains { path.hasPrefix($0 + "/") }
            let pathMatches = byPath[app.url.standardizedFileURL.path] ?? []
            let bundleMatches = (byBundle[app.bundleId] ?? []).filter {
                !matched.contains($0.id) && !reserved.contains($0.id)
            }
            let candidate = scan.apps[app.id]
                ?? (pathMatches.count == 1 ? pathMatches[0] : nil)
                ?? (authoritative && !app.bundleId.isEmpty && existingByBundle[app.bundleId]?.count == 1
                    && bundleMatches.count == 1 ? bundleMatches[0] : nil)
            if let fresh = candidate, !matched.contains(fresh.id) {
                matched.insert(fresh.id)
                firstMissingAt.removeValue(forKey: app.id)
                app.url = fresh.url
                app.version = fresh.version
                app.build = fresh.build
                app.addedDate = fresh.addedDate
                app.lastOpenedDate = fresh.lastOpenedDate
                app.isSourceUnavailable = false
                return app
            }
            app.isSourceUnavailable = true
            guard authoritative else {
                // Offline, disabled, removed or unreadable sources are not deletion evidence.
                firstMissingAt.removeValue(forKey: app.id)
                return app
            }
            stillMissing.insert(app.id)
            if let first = firstMissingAt[app.id], now.timeIntervalSince(first) >= removalGracePeriod {
                return nil
            }
            firstMissingAt[app.id] = firstMissingAt[app.id] ?? now
            return app
        }
        var result: [LaunchpadGroup] = []
        for var group in groups {
            group.apps = group.apps.compactMap { updated($0) }
            if !group.apps.isEmpty { result.append(group) }
        }
        let hiddenResult = hidden.compactMap { updated($0) }
        firstMissingAt = firstMissingAt.filter { stillMissing.contains($0.key) }
        let cap = max(1, capacity)
        var page = result.map(\.page).max() ?? 0
        var count = result.filter { $0.page == page }.count
        var order = (result.filter { $0.page == page }.map(\.order).max() ?? -1) + 1
        let newApps = scan.apps.values.filter { !matched.contains($0.id) }.sorted {
            let comparison = $0.displayName.localizedStandardCompare($1.displayName)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
        for app in newApps {
            if count >= cap { page += 1; count = 0; order = 0 }
            result.append(LaunchpadGroup(id: UUID().uuidString, name: app.displayName,
                isFolder: false, page: page, order: order, apps: [app]))
            count += 1
            order += 1
        }
        return (LayoutNormalizer.normalize(result, capacity: cap), hiddenResult)
    }
}

enum LayoutNormalizer {
    static func normalize(_ groups: [LaunchpadGroup], capacity: Int) -> [LaunchpadGroup] {
        let cap = max(1, capacity)
        let grouped = Dictionary(grouping: groups, by: \.page)
        var buckets = grouped.keys.sorted().map { key in
            grouped[key]!.sorted { $0.order == $1.order ? $0.id < $1.id : $0.order < $1.order }
        }
        var page = 0
        while page < buckets.count {
            if buckets[page].count > cap {
                let overflow = Array(buckets[page].dropFirst(cap))
                buckets[page] = Array(buckets[page].prefix(cap))
                if page + 1 < buckets.count { buckets[page + 1].insert(contentsOf: overflow, at: 0) }
                else { buckets.append(overflow) }
            }
            page += 1
        }
        return buckets.enumerated().flatMap { page, bucket in
            bucket.enumerated().map { order, original in
                var group = original
                group.page = page
                group.order = order
                for index in group.apps.indices { group.apps[index].order = index }
                if !group.isFolder, let app = group.apps.first { group.name = app.displayName }
                return group
            }
        }
    }
}
