import Foundation
import AppKit
import SwiftUI
import CoreData
import Combine

// MARK: - AppIconRepository (Reconstructed from LaunchOS/AppIconRepository.swift)

public final class AppIconRepository {
    public static let shared = AppIconRepository()

    private let cache = NSCache<NSString, NSImage>()
    private let folderIconQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let colorCache = NSCache<NSString, NSNumber>()
    private let lock = NSLock()
    private let persistentCacheDirectoryURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        persistentCacheDirectoryURL = appSupport
            .appendingPathComponent("LaunchOSReplica", isDirectory: true)
            .appendingPathComponent("AppIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: persistentCacheDirectoryURL, withIntermediateDirectories: true)
        cache.countLimit = 400
    }

    func cachedIcon(for app: LaunchpadApp, pointSize: CGFloat) -> NSImage? {
        cache.object(forKey: "\(app.bundleId)|\(app.url.path)|\(Int(pointSize))" as NSString)
    }

    func folderIcon(for app: LaunchpadApp) async -> NSImage {
        if let cached = cachedIcon(for: app, pointSize: 128) { return cached }
        let path = app.url.path
        let image: NSImage = await withCheckedContinuation { continuation in
            folderIconQueue.addOperation {
                let image = NSWorkspace.shared.icon(forFile: path).copy() as! NSImage
                image.size = NSSize(width: 128, height: 128)
                continuation.resume(returning: image)
            }
        }
        cache.setObject(image, forKey: "\(app.bundleId)|\(path)|128" as NSString)
        return image
    }

    public func icon(for app: LaunchpadApp, pointSize: CGFloat = 128) -> NSImage {
        let key = "\(app.bundleId)|\(app.url.path)|\(Int(pointSize))" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: app.url.path)
        img.size = NSSize(width: pointSize, height: pointSize)
        cache.setObject(img, forKey: key)
        return img
    }

    public func icon(for path: String, pointSize: CGFloat = 128) -> NSImage {
        let key = "path|\(path)|\(Int(pointSize))" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: path)
        img.size = NSSize(width: pointSize, height: pointSize)
        cache.setObject(img, forKey: key)
        return img
    }

    public func dominantHue(for app: LaunchpadApp) -> Double {
        let key = app.bundleId as NSString
        if let cached = colorCache.object(forKey: key) {
            return cached.doubleValue
        }
        let img = icon(for: app, pointSize: 32)
        guard let tiff = img.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else {
            return 0
        }
        var rTotal: Double = 0
        var gTotal: Double = 0
        var bTotal: Double = 0
        var count: Double = 0
        let w = bitmap.pixelsWide
        let h = bitmap.pixelsHigh
        for x in stride(from: 0, to: w, by: 2) {
            for y in stride(from: 0, to: h, by: 2) {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.25 {
                    rTotal += Double(c.redComponent)
                    gTotal += Double(c.greenComponent)
                    bTotal += Double(c.blueComponent)
                    count += 1
                }
            }
        }
        guard count > 0 else { return 0 }
        let avg = NSColor(srgbRed: rTotal / count, green: gTotal / count, blue: bTotal / count, alpha: 1.0)
        let hue = Double(avg.hueComponent)
        colorCache.setObject(NSNumber(value: hue), forKey: key)
        return hue
    }
}

// MARK: - Reorganize Layout Rules (Reconstructed from ReorganizeLayoutWindowController.swift)

public enum ReorganizeSortMethod: String, CaseIterable, Identifiable {
    case currentOrder = "currentOrder"
    case name = "name"
    case dateAdded = "dateAdded"
    case lastUsed = "lastUsed"
    case iconColor = "iconColor"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .currentOrder: return "当前顺序"
        case .name: return "应用名称"
        case .dateAdded: return "添加日期"
        case .lastUsed: return "上次使用"
        case .iconColor: return "图标颜色"
        }
    }
}

public enum ReorganizeFolderPlacement: String, CaseIterable, Identifiable {
    case keep = "keep"
    case front = "front"
    case back = "back"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .keep: return "与应用混排"
        case .front: return "应用之前"
        case .back: return "应用之后"
        }
    }
}

public enum ReorganizeApplePlacement: String, CaseIterable, Identifiable {
    case keep = "keep"
    case front = "front"
    case back = "back"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .keep: return "与其他应用混排"
        case .front: return "其他应用前"
        case .back: return "其他应用后"
        }
    }
}

public enum ReorganizePageScope: String, CaseIterable, Identifiable {
    case allPages = "allPages"
    case currentPage = "currentPage"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .allPages: return "全部页面"
        case .currentPage: return "当前页面"
        }
    }
}

public struct ReorganizeRules {
    public var sortMethod: ReorganizeSortMethod = .name
    public var sortDirection: SortOrderOption = .ascending
    public var folderPlacement: ReorganizeFolderPlacement = .front
    public var removesAllFolders: Bool = false
    public var sortsFolderContents: Bool = true
    public var fillsEmptySlots: Bool = true
    public var appleAppPlacement: ReorganizeApplePlacement = .keep
    public var pageScope: ReorganizePageScope = .allPages
    public init() {}
}

// MARK: - ApplicationManager & LaunchpadDataManager

public final class ApplicationManager: ObservableObject {
    public static let shared = ApplicationManager()

    @Published public private(set) var allGroups: [LaunchpadGroup] = []
    @Published public private(set) var filteredGroups: [LaunchpadGroup] = []
    @Published public private(set) var hiddenApps: [LaunchpadApp] = []
    @Published public private(set) var sources: [AppSourceItem] = []
    private var effectiveSearchQuery = ""
    private lazy var searchScheduler = SearchQueryScheduler { [weak self] query in
        guard let self else { return }
        if self.effectiveSearchQuery.isEmpty && !query.isEmpty {
            self.searchReturnPosition = AppState.shared.currentPage
        } else if !self.effectiveSearchQuery.isEmpty && query.isEmpty,
                  let page = self.searchReturnPosition {
            AppState.shared.currentPage = page
        }
        self.effectiveSearchQuery = query
        self.applyFilterAndSort()
    }
    @Published public var currentSearchQuery: String = "" {
        didSet { searchScheduler.submit(currentSearchQuery) }
    }
    public func flushSearchQuery() { searchScheduler.flush() }
    public var searchReturnPosition: Int? = nil
    @Published public var selectedSearchAppID: String? = nil
    @Published public var openedFolderID: String? = nil
    @Published public var selectedGroupIDs: Set<String> = []
    @Published public var isUninstallJiggleMode: Bool = false
    /// In-place title editor target on the main grid (`LaunchpadGroupView.titleEditorView`, `#0x158`)
    @Published public var inlineRenamingGroupID: String? = nil
    /// In-place title editor target inside an opened folder
    @Published public var inlineRenamingFolderAppID: String? = nil
    /// Status toast message (`LaunchpadContentView.showStatusMessage`, `0x10010f7c4`)
    @Published public var statusToastMessage: String? = nil
    private var statusToastWorkItem: DispatchWorkItem? = nil

    public func showStatusToast(_ message: String, duration: TimeInterval = 2.2) {
        statusToastWorkItem?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            statusToastMessage = message
        }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeInOut(duration: 0.2)) {
                self?.statusToastMessage = nil
            }
        }
        statusToastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    public let defaultSystemDirectories: [(String, AppSourceType)] = [
        ("/Applications", .system),
        ("/System/Applications", .system),
        ("/System/Applications/Utilities", .system),
        ("/System/Cryptexes/App/System/Applications", .system),
        ((NSHomeDirectory() as NSString).appendingPathComponent("Applications"), .userHome)
    ]

    public let coreServicesAllowlist: Set<String> = [
        "/System/Library/CoreServices/Finder.app",
        "/System/Library/CoreServices/Applications/Directory Utility.app",
        "/System/Library/CoreServices/Applications/Screen Sharing.app",
        "/System/Library/CoreServices/Applications/Storage Management.app",
        "/System/Library/CoreServices/Applications/Wireless Diagnostics.app",
        "/System/Library/CoreServices/Applications/Archive Utility.app"
    ]

    private var cancellables = Set<AnyCancellable>()
    private let scanQueue = DispatchQueue(label: "app.launchos.replica.scan", qos: .utility)
    private var scanGeneration = 0
    @Published public private(set) var isScanning = false
    private var reconciler = LayoutReconciler()
    private var missingAppRescan: DispatchWorkItem?
    private struct DragSnapshot {
        let groups: [LaunchpadGroup]
        let page: Int
        let folder: String?
        let selection: Set<String>
    }
    private var dragLayout = ReversibleSession<DragSnapshot>()
    private var scanDeferred = false
    @Published public private(set) var isImporting = false
    private let importJob = BackgroundImportJob<DatabaseLayoutImport>()
    private var layoutRevision = 0

    public func beginDragLayout() {
        dragLayout.begin(DragSnapshot(groups: allGroups, page: AppState.shared.currentPage,
            folder: openedFolderID, selection: selectedGroupIDs))
    }
    public func cancelDragLayout() {
        guard let snapshot = dragLayout.finish() else { return }
        allGroups = snapshot.groups
        openedFolderID = snapshot.folder
        selectedGroupIDs = snapshot.selection
        AppState.shared.currentPage = snapshot.page
        applyFilterAndSort()
        resumeDeferredScan()
    }
    public func commitDragLayout() {
        guard dragLayout.finish() != nil else { return }
        saveLayoutToCoreData()
        applyFilterAndSort()
        resumeDeferredScan()
    }
    private func resumeDeferredScan() {
        if scanDeferred { scanDeferred = false; scanApplications() }
    }



    private init() {
        loadSourcesFromCoreData()
        loadLayoutFromCoreData()
        if allGroups.isEmpty {
            // Defer until singleton initialization is complete; never block launch on database IO.
            DispatchQueue.main.async { [weak self] in
                self?.importFromExistingLaunchOSDatabaseIfAvailable { _ in self?.scanApplications() }
            }
        } else { scanApplications() }

        NotificationCenter.default.publisher(for: .preferencesChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applyFilterAndSort()
            }
            .store(in: &cancellables)
    }

    // MARK: - App Source Management

    public func loadSourcesFromCoreData(createDefaultsIfEmpty: Bool = true) {
        let ctx = PersistenceController.shared.viewContext
        let req = NSFetchRequest<SourceEntity>(entityName: "SourceEntity")
        let entities = (try? ctx.fetch(req)) ?? []

        if entities.isEmpty && createDefaultsIfEmpty
            && !UserDefaults.standard.bool(forKey: "didInitializeAppSources") {
            for (path, sType) in defaultSystemDirectories {
                let entity = SourceEntity(context: ctx)
                entity.id = UUID()
                entity.path = path
                entity.enabled = true
                entity.type = Int64(sType.rawValue)
            }
            PersistenceController.shared.save()
        }

        let refreshed = (try? ctx.fetch(req)) ?? []
        UserDefaults.standard.set(true, forKey: "didInitializeAppSources")
        self.sources = refreshed.compactMap { ent in
            guard let path = ent.path else { return nil }
            let id = ent.id ?? UUID()
            let t = AppSourceType(rawValue: Int(ent.type)) ?? .external
            return AppSourceItem(id: id, path: path, enabled: ent.enabled, type: t)
        }.sorted { $0.type.rawValue < $1.type.rawValue || ($0.type == $1.type && $0.path < $1.path) }

        AppState.shared.customAppDirectoryCount = sources.filter { $0.isCustom && $0.enabled }.count
        FinderMonitor.shared.startWatching(paths: sources.filter(\.enabled).map(\.path))
    }

    public func toggleSource(_ source: AppSourceItem, enabled: Bool) {
        let ctx = PersistenceController.shared.viewContext
        let req = NSFetchRequest<SourceEntity>(entityName: "SourceEntity")
        req.predicate = NSPredicate(format: "path == %@", source.path)
        if let entity = try? ctx.fetch(req).first {
            entity.enabled = enabled
            PersistenceController.shared.save()
            loadSourcesFromCoreData()
            scanApplications()
        }
    }

    public func addCustomSourceDirectory(_ url: URL) {
        let path = url.path
        guard !sources.contains(where: { $0.path == path }) else { return }
        let ctx = PersistenceController.shared.viewContext
        let entity = SourceEntity(context: ctx)
        entity.id = UUID()
        entity.path = path
        entity.enabled = true
        entity.type = Int64(AppSourceType.external.rawValue)
        PersistenceController.shared.save()
        loadSourcesFromCoreData()
        scanApplications()
    }

    public func removeCustomSourceDirectory(_ source: AppSourceItem) {
        guard source.isCustom else { return }
        let ctx = PersistenceController.shared.viewContext
        let req = NSFetchRequest<SourceEntity>(entityName: "SourceEntity")
        req.predicate = NSPredicate(format: "path == %@", source.path)
        if let list = try? ctx.fetch(req) {
            list.forEach { ctx.delete($0) }
            PersistenceController.shared.save()
            loadSourcesFromCoreData()
            scanApplications()
        }
    }

    // MARK: - Application Scanning & Metadata

    public func scanApplications() {
        dispatchPrecondition(condition: .onQueue(.main))
        scanGeneration &+= 1
        guard !isScanning else { return } // At most one active scan and one latest pending snapshot.
        beginScan()
    }

    private func beginScan() {
        guard !dragLayout.isActive, !isImporting else { scanDeferred = true; return }
        let generation = scanGeneration
        let snapshot = sources
        let allowlist = coreServicesAllowlist
        isScanning = true
        scanQueue.async { [weak self] in
            let result = ApplicationScanner.scan(sources: snapshot, allowlist: allowlist)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanning = false
                guard generation == self.scanGeneration else { self.beginScan(); return }
                guard !self.dragLayout.isActive, !self.isImporting else { self.scanDeferred = true; return }
                self.reconcileScannedAppsWithDatabase(result)
            }
        }
    }


    // MARK: - Core Data Synchronization

    private func reconcileScannedAppsWithDatabase(_ scan: ApplicationScanResult) {
        let result = reconciler.reconcile(groups: allGroups, hidden: hiddenApps,
            scan: scan, capacity: AppState.shared.pageCapacity)
        allGroups = result.groups
        hiddenApps = result.hidden
        AppState.shared.hiddenAppCount = hiddenApps.count
        saveLayoutToCoreData()
        applyFilterAndSort()
        missingAppRescan?.cancel()
        missingAppRescan = nil
        if !reconciler.firstMissingAt.isEmpty {
            let work = DispatchWorkItem { [weak self] in self?.scanApplications() }
            missingAppRescan = work
            DispatchQueue.main.asyncAfter(deadline: .now() + reconciler.removalGracePeriod + 0.1, execute: work)
        }
    }

    private func normalizePagesAndOrders(_ groups: [LaunchpadGroup]) -> [LaunchpadGroup] {
        LayoutNormalizer.normalize(groups, capacity: AppState.shared.pageCapacity)
    }


    public func loadLayoutFromCoreData() {
        let ctx = PersistenceController.shared.viewContext
        let groupReq = NSFetchRequest<GroupEntity>(entityName: "GroupEntity")
        groupReq.sortDescriptors = [
            NSSortDescriptor(key: "page", ascending: true),
            NSSortDescriptor(key: "order", ascending: true)
        ]
        let groupEntities = (try? ctx.fetch(groupReq)) ?? []

        var loadedGroups: [LaunchpadGroup] = []
        var loadedHidden: [LaunchpadApp] = []

        for gEnt in groupEntities {
            let appSet = (gEnt.apps?.array as? [AppEntity]) ?? []
            var groupApps: [LaunchpadApp] = []
            for (idx, aEnt) in appSet.enumerated() {
                guard let url = aEnt.url else { continue }
                let app = LaunchpadApp(
                    id: aEnt.id ?? UUID().uuidString,
                    name: aEnt.name ?? url.deletingPathExtension().lastPathComponent,
                    defaultName: aEnt.bundleName ?? aEnt.name ?? "",
                    alias: aEnt.alias,
                    bundleId: aEnt.bundleId ?? "",
                    bundleName: aEnt.bundleName ?? "",
                    url: url,
                    category: aEnt.category ?? "",
                    version: aEnt.version ?? "",
                    build: aEnt.build ?? "",
                    order: Int(aEnt.order > 0 ? aEnt.order : Int64(idx)),
                    hidden: aEnt.hidden,
                    addedDate: Date.distantPast,
                    lastOpenedDate: Date.distantPast,
                    isSourceUnavailable: !FileManager.default.fileExists(atPath: url.path)
                )
                if app.hidden {
                    loadedHidden.append(app)
                } else {
                    groupApps.append(app)
                }
            }
            if !groupApps.isEmpty {
                loadedGroups.append(
                    LaunchpadGroup(
                        id: gEnt.id ?? UUID().uuidString,
                        name: gEnt.name ?? groupApps.first?.displayName ?? "Folder",
                        isFolder: gEnt.isFolder,
                        page: Int(gEnt.page),
                        order: Int(gEnt.order),
                        apps: groupApps
                    )
                )
            }
        }

        // Also fetch ungrouped hidden AppEntity records
        let hiddenReq = NSFetchRequest<AppEntity>(entityName: "AppEntity")
        hiddenReq.predicate = NSPredicate(format: "hidden == YES")
        if let hiddenEntities = try? ctx.fetch(hiddenReq) {
            for aEnt in hiddenEntities {
                guard let url = aEnt.url else { continue }
                let id = aEnt.id ?? UUID().uuidString
                if !loadedHidden.contains(where: { $0.id == id }) {
                    loadedHidden.append(
                        LaunchpadApp(
                            id: id,
                            name: aEnt.name ?? url.deletingPathExtension().lastPathComponent,
                            defaultName: aEnt.bundleName ?? aEnt.name ?? "",
                            alias: aEnt.alias,
                            bundleId: aEnt.bundleId ?? "",
                            bundleName: aEnt.bundleName ?? "",
                            url: url,
                            category: aEnt.category ?? "",
                            version: aEnt.version ?? "",
                            build: aEnt.build ?? "",
                            order: Int(aEnt.order),
                            hidden: true,
                            addedDate: Date.distantPast,
                            lastOpenedDate: Date.distantPast,
                            isSourceUnavailable: !FileManager.default.fileExists(atPath: url.path)
                        )
                    )
                }
            }
        }

        self.allGroups = loadedGroups
        self.hiddenApps = loadedHidden
        AppState.shared.hiddenAppCount = loadedHidden.count
    }

    @discardableResult
    public func saveLayoutToCoreData() -> Bool {
        guard !dragLayout.isActive else { return false } // Preview changes commit only on drop.
        layoutRevision &+= 1

        let context = PersistenceController.shared.viewContext
        do {
            try LayoutStore.apply(groups: allGroups, hidden: hiddenApps, to: context)
            if context.hasChanges { try context.save() }
            return true
        } catch {
            context.rollback()
            loadLayoutFromCoreData()
            showStatusToast("布局保存失败：\(error.localizedDescription)")
            return false
        }
    }


    // MARK: - Filtering & Sorting

    public func applyFilterAndSort() {
        let q = effectiveSearchQuery
        let state = AppState.shared

        if !q.isEmpty {
            let candidates = allGroups.flatMap(\.apps) + (state.showHiddenAppsInSearch ? hiddenApps : [])
            let matchingApps = AppSearchIndex.ranked(candidates, query: q)

            self.filteredGroups = matchingApps.enumerated().map { idx, app in
                LaunchpadGroup(
                    id: "search-\(app.id)",
                    name: app.displayName,
                    isFolder: false,
                    page: idx / state.pageCapacity,
                    order: idx % state.pageCapacity,
                    apps: [app]
                )
            }

            // Auto-select the first result, or maintain current selection if still matching
            if let sel = selectedSearchAppID, matchingApps.contains(where: { $0.id == sel }) {
                // keep selection
            } else {
                selectedSearchAppID = matchingApps.first?.id
            }
            return
        }

        selectedSearchAppID = nil

        if state.sortBy == .custom {
            self.filteredGroups = allGroups
            return
        }

        // Non-custom dynamic sort
        let sorted = allGroups.sorted { lhs, rhs in
            let asc = state.sortOrder == .ascending
            switch state.sortBy {
            case .custom:
                return lhs.order < rhs.order
            case .name:
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                return asc ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            case .added:
                let lDate = lhs.primaryApp?.addedDate ?? .distantPast
                let rDate = rhs.primaryApp?.addedDate ?? .distantPast
                return asc ? (lDate < rDate) : (lDate > rDate)
            case .opened:
                let lDate = lhs.primaryApp?.lastOpenedDate ?? .distantPast
                let rDate = rhs.primaryApp?.lastOpenedDate ?? .distantPast
                return asc ? (lDate < rDate) : (lDate > rDate)
            }
        }

        let cap = state.pageCapacity
        self.filteredGroups = sorted.enumerated().map { idx, grp in
            var copy = grp
            copy.page = idx / cap
            copy.order = idx % cap
            return copy
        }
    }

    // MARK: - Search Selection Navigation & Launch

    public func moveSearchSelection(deltaRow: Int, deltaCol: Int, cols: Int) {
        let matchingApps = filteredGroups.compactMap { $0.primaryApp }
        guard !matchingApps.isEmpty else { return }

        let currentIndex = matchingApps.firstIndex(where: { $0.id == selectedSearchAppID }) ?? 0
        let total = matchingApps.count
        var nextIndex = currentIndex

        if deltaRow != 0 {
            nextIndex += deltaRow * cols
        }
        if deltaCol != 0 {
            nextIndex += deltaCol
        }

        nextIndex = max(0, min(total - 1, nextIndex))
        selectedSearchAppID = matchingApps[nextIndex].id
    }

    public func cycleSearchSelection(forward: Bool) {
        let matchingApps = filteredGroups.compactMap { $0.primaryApp }
        guard !matchingApps.isEmpty else { return }

        let currentIndex = matchingApps.firstIndex(where: { $0.id == selectedSearchAppID }) ?? 0
        let total = matchingApps.count
        let nextIndex = forward ? ((currentIndex + 1) % total) : ((currentIndex - 1 + total) % total)
        selectedSearchAppID = matchingApps[nextIndex].id
    }

    public func launchSelectedSearchApp() {
        flushSearchQuery()
        let matchingApps = filteredGroups.compactMap { $0.primaryApp }
        guard let app = matchingApps.first(where: { $0.id == selectedSearchAppID }) ?? matchingApps.first else {
            return
        }
        LaunchpadWindowController.shared.hide()
        launchApp(app)
    }

    public func removeAppRecord(_ app: LaunchpadApp) {
        scanGeneration &+= 1 // Do not let an in-flight pre-uninstall snapshot reinsert the app.
        for i in allGroups.indices.reversed() {
            allGroups[i].apps.removeAll { $0.id == app.id }
            if allGroups[i].apps.isEmpty {
                allGroups.remove(at: i)
            } else if allGroups[i].apps.count == 1 && allGroups[i].isFolder {
                allGroups[i].isFolder = false
                allGroups[i].name = allGroups[i].apps[0].displayName
            }
        }
        hiddenApps.removeAll { $0.id == app.id }
        AppState.shared.hiddenAppCount = hiddenApps.count
        allGroups = normalizePagesAndOrders(allGroups)
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    public var totalPages: Int {
        max(1, (filteredGroups.map { $0.page }.max() ?? 0) + 1)
    }

    public func groups(forPage page: Int) -> [LaunchpadGroup] {
        filteredGroups
            .filter { $0.page == page }
            .sorted { $0.order < $1.order }
    }

    // MARK: - Interactive Operations (Move, Folder, Hide, Rename, Reorganize)

    /// Reorders `draggedID` before or after `targetID` (replicates `LaunchpadContentView` live slot shift & drop commit at `0x10010c3d8`–`0x100114954`).
    public func reorderGroup(draggedID: String, targetID: String, insertAfter: Bool = false, save: Bool = true) {
        guard draggedID != targetID else { return }
        guard let sourceIdx = allGroups.firstIndex(where: { $0.id == draggedID }),
              let targetIdx = allGroups.firstIndex(where: { $0.id == targetID }) else { return }

        let targetPage = allGroups[targetIdx].page
        var dragged = allGroups.remove(at: sourceIdx)
        dragged.page = targetPage

        var pageItems = allGroups
            .filter { $0.page == targetPage }
            .sorted { $0.order < $1.order }

        let maxSlotInPage = max(0, AppState.shared.pageCapacity - 1)
        if let targetPosInPage = pageItems.firstIndex(where: { $0.id == targetID }) {
            let rawInsert = insertAfter ? targetPosInPage + 1 : targetPosInPage
            let insertAt = min(max(0, rawInsert), min(pageItems.count, maxSlotInPage))
            pageItems.insert(dragged, at: insertAt)
        } else {
            let insertAt = min(pageItems.count, maxSlotInPage)
            pageItems.insert(dragged, at: insertAt)
        }

        for i in pageItems.indices {
            pageItems[i].order = i
        }
        allGroups.removeAll { $0.page == targetPage }
        allGroups.append(contentsOf: pageItems)

        allGroups = normalizePagesAndOrders(allGroups)
        if save {
            saveLayoutToCoreData()
        }
        applyFilterAndSort()
    }

    /// Moves `draggedID` onto `targetPage` (at `preferredSlotIndex` or the last slot on `targetPage`),
    /// replicating `pendingDropAction == 3` `.moveToEnd` (`0x100113c98`) & cross-page edge transfer (`0x10011064c`–`0x1001124e4`).
    /// When `targetPage` is already full (`count == pageCapacity`), inserts at `min(preferredSlotIndex, pageCapacity - 1)`
    /// so `normalizePagesAndOrders` overflows the page's previous last item to `targetPage + 1` while keeping `dragged` on `targetPage`.
    public func moveGroupToEndOfPage(draggedID: String, targetPage: Int, preferredSlotIndex: Int? = nil, save: Bool = true) {
        guard let sourceIdx = allGroups.firstIndex(where: { $0.id == draggedID }) else { return }
        var dragged = allGroups.remove(at: sourceIdx)
        var pageItems = allGroups
            .filter { $0.page == targetPage }
            .sorted { $0.order < $1.order }
        dragged.page = targetPage

        let maxSlotInPage = max(0, AppState.shared.pageCapacity - 1)
        let desiredSlot = preferredSlotIndex ?? pageItems.count
        let insertAt = min(max(0, desiredSlot), min(pageItems.count, maxSlotInPage))
        pageItems.insert(dragged, at: insertAt)

        for i in pageItems.indices {
            pageItems[i].order = i
        }
        allGroups.removeAll { $0.page == targetPage }
        allGroups.append(contentsOf: pageItems)

        allGroups = normalizePagesAndOrders(allGroups)
        if save {
            saveLayoutToCoreData()
        }
        applyFilterAndSort()
    }

    /// Merges one or more dragged groups into `targetID` (replicates `LaunchpadDataManager` merge & multi-drag folder creation at `0x10010c3d8` & `0x100145150`).
    public func mergeGroups(draggedIDs: [String], intoTargetID targetID: String) {
        let validSourceIDs = draggedIDs.filter { $0 != targetID }
        guard !validSourceIDs.isEmpty,
              let targetIdx = allGroups.firstIndex(where: { $0.id == targetID }) else { return }

        let targetGroup = allGroups[targetIdx]
        // Observed at `0x1001134a0`: Folders cannot merge into another group; only single-app groups merge
        let sourceGroups = validSourceIDs.compactMap { id in
            allGroups.first(where: { $0.id == id && !$0.isFolder })
        }
        let incomingApps = sourceGroups.flatMap { $0.apps }
        guard !incomingApps.isEmpty else { return }

        var updatedTarget = targetGroup
        let combinedApps = updatedTarget.apps + incomingApps
        if !updatedTarget.isFolder {
            updatedTarget.isFolder = true
            updatedTarget.name = suggestFolderName(for: combinedApps)
        }
        updatedTarget.apps = combinedApps
        allGroups[targetIdx] = updatedTarget

        let removedSet = Set(sourceGroups.map { $0.id })
        allGroups.removeAll { removedSet.contains($0.id) }
        selectedGroupIDs.removeAll()

        allGroups = normalizePagesAndOrders(allGroups)
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    public func moveGroup(draggedID: String, toTargetID targetID: String, mergeIntoFolder: Bool = false) {
        if mergeIntoFolder {
            mergeGroups(draggedIDs: [draggedID], intoTargetID: targetID)
        } else {
            reorderGroup(draggedID: draggedID, targetID: targetID, insertAfter: false, save: true)
        }
    }

    public func createFolder(withGroupIDs ids: Set<String>, name: String? = nil) {
        let targets = allGroups.filter { ids.contains($0.id) }.sorted { ($0.page, $0.order) < ($1.page, $1.order) }
        guard let first = targets.first else { return }
        let apps = targets.flatMap { $0.apps }
        guard apps.count > 1 else { return }

        let folderName = name ?? suggestFolderName(for: apps)
        let newFolder = LaunchpadGroup(
            id: UUID().uuidString,
            name: folderName,
            isFolder: true,
            page: first.page,
            order: first.order,
            apps: apps
        )

        // Replace at `first`'s exact position on `first.page`
        var pageItems = allGroups
            .filter { $0.page == first.page }
            .sorted { $0.order < $1.order }
        let insertIndex = pageItems.firstIndex(where: { $0.id == first.id }) ?? pageItems.count
        pageItems.removeAll { ids.contains($0.id) }
        let clampedInsert = min(max(0, insertIndex), pageItems.count)
        pageItems.insert(newFolder, at: clampedInsert)
        for i in pageItems.indices {
            pageItems[i].order = i
        }

        allGroups.removeAll { $0.page == first.page || ids.contains($0.id) }
        allGroups.append(contentsOf: pageItems)
        allGroups = normalizePagesAndOrders(allGroups)
        selectedGroupIDs.removeAll()
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    /// Replicates `LaunchpadDataManager.ungroupFolder` (`0x100089060` & `0x1001429c0`):
    /// Replaces the folder at its exact slot on `folder.page` with its constituent apps in order, and cascades any page overflow.
    public func ungroupFolder(groupID: String) {
        guard let idx = allGroups.firstIndex(where: { $0.id == groupID }) else { return }
        let folder = allGroups[idx]
        let basePage = folder.page

        var pageItems = allGroups
            .filter { $0.page == basePage }
            .sorted { $0.order < $1.order }
        let folderPos = pageItems.firstIndex(where: { $0.id == groupID }) ?? pageItems.count
        pageItems.removeAll { $0.id == groupID }

        let expandedSingles: [LaunchpadGroup] = folder.apps.enumerated().map { offset, app in
            LaunchpadGroup(
                id: UUID().uuidString,
                name: app.displayName,
                isFolder: false,
                page: basePage,
                order: folderPos + offset,
                apps: [app]
            )
        }
        let insertPos = min(max(0, folderPos), pageItems.count)
        pageItems.insert(contentsOf: expandedSingles, at: insertPos)
        for i in pageItems.indices {
            pageItems[i].order = i
        }

        allGroups.removeAll { $0.page == basePage || $0.id == groupID }
        allGroups.append(contentsOf: pageItems)

        if openedFolderID == groupID {
            openedFolderID = nil
        }
        allGroups = normalizePagesAndOrders(allGroups)
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    /// Reorders an app inside an opened folder (`openedFolderAppViews`, `0x10011a428`–`0x10011ab00`).
    public func reorderAppInFolder(
        folderID: String,
        draggedAppID: String,
        targetAppID: String,
        insertAfter: Bool = false,
        save: Bool = true
    ) {
        guard draggedAppID != targetAppID,
              let fIdx = allGroups.firstIndex(where: { $0.id == folderID }) else { return }
        var apps = allGroups[fIdx].apps
        guard let srcIdx = apps.firstIndex(where: { $0.id == draggedAppID }) else { return }
        let movedApp = apps.remove(at: srcIdx)
        if let dstIdx = apps.firstIndex(where: { $0.id == targetAppID }) {
            let insertAt = min(max(0, insertAfter ? dstIdx + 1 : dstIdx), apps.count)
            apps.insert(movedApp, at: insertAt)
        } else {
            apps.append(movedApp)
        }
        for i in apps.indices {
            apps[i].order = i
        }
        allGroups[fIdx].apps = apps
        if save {
            saveLayoutToCoreData()
        }
        applyFilterAndSort()
    }

    /// Moves an app to the end of an opened folder (`pendingDropAction == 3` inside opened folder at `0x10010d830`).
    public func moveAppToEndOfFolder(folderID: String, draggedAppID: String, save: Bool = true) {
        guard let fIdx = allGroups.firstIndex(where: { $0.id == folderID }) else { return }
        var apps = allGroups[fIdx].apps
        guard let srcIdx = apps.firstIndex(where: { $0.id == draggedAppID }) else { return }
        let movedApp = apps.remove(at: srcIdx)
        apps.append(movedApp)
        for i in apps.indices {
            apps[i].order = i
        }
        allGroups[fIdx].apps = apps
        if save {
            saveLayoutToCoreData()
        }
        applyFilterAndSort()
    }

    /// Detaches an app from `folderID` onto the main grid (replicates `0x10011abdc`–`0x10011b584`),
    /// auto-dissolving the folder if `<= 1` app remains, and returning the newly created single-app `LaunchpadGroup`.
    @discardableResult
    public func detachAppFromFolder(
        appID: String,
        folderID: String,
        targetPage: Int? = nil,
        targetOrder: Int? = nil,
        save: Bool = true
    ) -> LaunchpadGroup? {
        guard let idx = allGroups.firstIndex(where: { $0.id == folderID }) else { return nil }
        var folder = allGroups[idx]
        guard let appIdx = folder.apps.firstIndex(where: { $0.id == appID }) else { return nil }
        let removedApp = folder.apps.remove(at: appIdx)
        let destPage = targetPage ?? folder.page

        if folder.apps.isEmpty {
            allGroups.remove(at: idx)
            if openedFolderID == folderID { openedFolderID = nil }
        } else if folder.apps.count == 1 {
            folder.isFolder = false
            folder.name = folder.apps[0].displayName
            allGroups[idx] = folder
            if openedFolderID == folderID { openedFolderID = nil }
        } else {
            for i in folder.apps.indices {
                folder.apps[i].order = i
            }
            allGroups[idx] = folder
        }

        var pageItems = allGroups
            .filter { $0.page == destPage }
            .sorted { $0.order < $1.order }

        let defaultInsertOrder: Int
        if let folderPos = pageItems.firstIndex(where: { $0.id == folderID }) {
            defaultInsertOrder = folderPos + 1
        } else {
            defaultInsertOrder = pageItems.count
        }
        let insertAt = min(max(0, targetOrder ?? defaultInsertOrder), pageItems.count)

        let newGroup = LaunchpadGroup(
            id: UUID().uuidString,
            name: removedApp.displayName,
            isFolder: false,
            page: destPage,
            order: insertAt,
            apps: [removedApp]
        )
        pageItems.insert(newGroup, at: insertAt)
        for i in pageItems.indices {
            pageItems[i].order = i
        }
        allGroups.removeAll { $0.page == destPage }
        allGroups.append(contentsOf: pageItems)

        allGroups = normalizePagesAndOrders(allGroups)
        if save {
            saveLayoutToCoreData()
        }
        applyFilterAndSort()
        return allGroups.first(where: { $0.id == newGroup.id }) ?? newGroup
    }

    public func removeAppFromFolder(appID: String, folderID: String) {
        _ = detachAppFromFolder(appID: appID, folderID: folderID, save: true)
    }

    /// Moves an app from inside `folderID` directly to `targetPage` (`LaunchpadAppView.moveToPage:` when inside folder).
    public func moveFolderAppToPage(appID: String, folderID: String, targetPage: Int) {
        if openedFolderID == folderID {
            openedFolderID = nil
        }
        _ = detachAppFromFolder(appID: appID, folderID: folderID, targetPage: targetPage, targetOrder: Int.max, save: true)
    }

    /// Moves an app from inside `sourceFolderID` into `targetFolderID` (`LaunchpadAppView.moveToFolder:` when inside folder).
    public func moveFolderAppToAnotherFolder(appID: String, sourceFolderID: String, targetFolderID: String) {
        guard sourceFolderID != targetFolderID else { return }
        if let detached = detachAppFromFolder(appID: appID, folderID: sourceFolderID, save: false) {
            mergeGroups(draggedIDs: [detached.id], intoTargetID: targetFolderID)
        }
    }

    public func renameGroup(groupID: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = allGroups.firstIndex(where: { $0.id == groupID }) else { return }
        allGroups[idx].name = trimmed
        if !allGroups[idx].isFolder, !allGroups[idx].apps.isEmpty {
            allGroups[idx].apps[0].alias = trimmed
        }
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    public func renameAppInFolder(folderID: String, appID: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let fIdx = allGroups.firstIndex(where: { $0.id == folderID }),
              let aIdx = allGroups[fIdx].apps.firstIndex(where: { $0.id == appID }) else { return }
        allGroups[fIdx].apps[aIdx].alias = trimmed
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    public func hideApp(_ app: LaunchpadApp) {
        for i in allGroups.indices.reversed() {
            allGroups[i].apps.removeAll { $0.id == app.id }
            if allGroups[i].apps.isEmpty {
                allGroups.remove(at: i)
            } else if allGroups[i].apps.count == 1 && allGroups[i].isFolder {
                allGroups[i].isFolder = false
                allGroups[i].name = allGroups[i].apps[0].displayName
            }
        }
        var hiddenCopy = app
        hiddenCopy.hidden = true
        if !hiddenApps.contains(where: { $0.id == app.id }) {
            hiddenApps.append(hiddenCopy)
        }
        AppState.shared.hiddenAppCount = hiddenApps.count
        allGroups = normalizePagesAndOrders(allGroups)
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    public func hideApps(inGroupIDs ids: Set<String>) {
        let appsToHide = allGroups.filter { ids.contains($0.id) }.flatMap { $0.apps }
        for app in appsToHide {
            hideApp(app)
        }
        selectedGroupIDs.removeAll()
    }

    public func unhideApp(_ app: LaunchpadApp) {
        hiddenApps.removeAll { $0.id == app.id }
        var visible = app
        visible.hidden = false
        let lastPage = allGroups.map { $0.page }.max() ?? 0
        let lastOrder = (allGroups.filter { $0.page == lastPage }.map { $0.order }.max() ?? -1) + 1
        allGroups.append(
            LaunchpadGroup(
                id: UUID().uuidString,
                name: visible.displayName,
                isFolder: false,
                page: lastPage,
                order: lastOrder,
                apps: [visible]
            )
        )
        AppState.shared.hiddenAppCount = hiddenApps.count
        allGroups = normalizePagesAndOrders(allGroups)
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    public func moveGroupToPage(_ groupID: String, targetPage: Int) {
        moveItemsToPage(groupIDs: [groupID], targetPage: targetPage)
    }

    /// Moves one or more groups to `targetPage` (`LaunchpadContentView+MultiDrag.moveSelectedItemsToPage:` at `0x100145150`).
    public func moveItemsToPage(groupIDs: [String], targetPage: Int) {
        let idSet = Set(groupIDs)
        let moving = allGroups
            .filter { idSet.contains($0.id) }
            .sorted { ($0.page, $0.order) < ($1.page, $1.order) }
        guard !moving.isEmpty else { return }

        allGroups.removeAll { idSet.contains($0.id) }
        var maxOrder = (allGroups.filter { $0.page == targetPage }.map { $0.order }.max() ?? -1) + 1
        for var grp in moving {
            grp.page = targetPage
            grp.order = maxOrder
            maxOrder += 1
            allGroups.append(grp)
        }
        selectedGroupIDs.removeAll()
        allGroups = normalizePagesAndOrders(allGroups)
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    /// Moves one or more groups' apps into `targetFolderID` (`LaunchpadContentView+MultiDrag.moveSelectedItemsToFolder:` at `0x100145150`).
    public func moveAppsToFolder(groupIDs: [String], targetFolderID: String) {
        mergeGroups(draggedIDs: groupIDs, intoTargetID: targetFolderID)
    }

    public func reorganizeLayout(with rules: ReorganizeRules) {
        let currentPage = AppState.shared.currentPage
        let targetScopeGroups: [LaunchpadGroup]
        let untouchedGroups: [LaunchpadGroup]

        if rules.pageScope == .currentPage {
            targetScopeGroups = allGroups.filter { $0.page == currentPage }
            untouchedGroups = allGroups.filter { $0.page != currentPage }
        } else {
            targetScopeGroups = allGroups
            untouchedGroups = []
        }

        var workingGroups: [LaunchpadGroup] = []
        if rules.removesAllFolders {
            for grp in targetScopeGroups {
                for app in grp.apps {
                    workingGroups.append(
                        LaunchpadGroup(
                            id: UUID().uuidString,
                            name: app.displayName,
                            isFolder: false,
                            page: grp.page,
                            order: grp.order,
                            apps: [app]
                        )
                    )
                }
            }
        } else {
            workingGroups = targetScopeGroups.map { var g = $0; if rules.sortsFolderContents && g.isFolder { g.apps = sortApps(g.apps, method: rules.sortMethod, direction: rules.sortDirection) }; return g }
        }

        workingGroups.sort { lhs, rhs in
            // 1. Folder placement rule
            if rules.folderPlacement != .keep && lhs.isFolder != rhs.isFolder {
                return rules.folderPlacement == .front ? lhs.isFolder : rhs.isFolder
            }
            // 2. Apple App placement rule
            let lApple = !lhs.isFolder && (lhs.primaryApp?.isAppleSystemApp ?? false)
            let rApple = !rhs.isFolder && (rhs.primaryApp?.isAppleSystemApp ?? false)
            if rules.appleAppPlacement != .keep && lApple != rApple {
                return rules.appleAppPlacement == .front ? lApple : rApple
            }
            // 3. Sort method
            return compareGroups(lhs, rhs, method: rules.sortMethod, direction: rules.sortDirection)
        }

        let cap = AppState.shared.pageCapacity
        if rules.pageScope == .currentPage {
            for i in workingGroups.indices {
                workingGroups[i].page = currentPage
                workingGroups[i].order = i
            }
            allGroups = normalizePagesAndOrders(untouchedGroups + workingGroups)
        } else {
            for i in workingGroups.indices {
                if rules.fillsEmptySlots {
                    workingGroups[i].page = i / cap
                    workingGroups[i].order = i % cap
                } else {
                    workingGroups[i].order = i
                }
            }
            allGroups = normalizePagesAndOrders(workingGroups)
        }

        AppState.shared.sortBy = .custom
        saveLayoutToCoreData()
        applyFilterAndSort()
    }

    private func sortApps(_ apps: [LaunchpadApp], method: ReorganizeSortMethod, direction: SortOrderOption) -> [LaunchpadApp] {
        let asc = direction == .ascending
        return apps.sorted { lhs, rhs in
            switch method {
            case .currentOrder:
                return lhs.order < rhs.order
            case .name:
                let cmp = lhs.displayName.localizedStandardCompare(rhs.displayName)
                return asc ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            case .dateAdded:
                return asc ? (lhs.addedDate < rhs.addedDate) : (lhs.addedDate > rhs.addedDate)
            case .lastUsed:
                return asc ? (lhs.lastOpenedDate < rhs.lastOpenedDate) : (lhs.lastOpenedDate > rhs.lastOpenedDate)
            case .iconColor:
                let lHue = AppIconRepository.shared.dominantHue(for: lhs)
                let rHue = AppIconRepository.shared.dominantHue(for: rhs)
                return asc ? (lHue < rHue) : (lHue > rHue)
            }
        }
    }

    private func compareGroups(_ lhs: LaunchpadGroup, _ rhs: LaunchpadGroup, method: ReorganizeSortMethod, direction: SortOrderOption) -> Bool {
        let asc = direction == .ascending
        switch method {
        case .currentOrder:
            return (lhs.page, lhs.order) < (rhs.page, rhs.order)
        case .name:
            let cmp = lhs.name.localizedStandardCompare(rhs.name)
            return asc ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        case .dateAdded:
            let lDate = lhs.primaryApp?.addedDate ?? .distantPast
            let rDate = rhs.primaryApp?.addedDate ?? .distantPast
            return asc ? (lDate < rDate) : (lDate > rDate)
        case .lastUsed:
            let lDate = lhs.primaryApp?.lastOpenedDate ?? .distantPast
            let rDate = rhs.primaryApp?.lastOpenedDate ?? .distantPast
            return asc ? (lDate < rDate) : (lDate > rDate)
        case .iconColor:
            let lHue = lhs.primaryApp.map { AppIconRepository.shared.dominantHue(for: $0) } ?? 0
            let rHue = rhs.primaryApp.map { AppIconRepository.shared.dominantHue(for: $0) } ?? 0
            return asc ? (lHue < rHue) : (lHue > rHue)
        }
    }

    private func suggestFolderName(for apps: [LaunchpadApp]) -> String {
        guard let cat = apps.first?.category else { return "文件夹" }
        if cat.contains("developer") { return "开发者工具" }
        if cat.contains("productivity") { return "效率" }
        if cat.contains("graphics") { return "图形与设计" }
        if cat.contains("video") || cat.contains("music") || cat.contains("entertainment") { return "影音娱乐" }
        if cat.contains("social") { return "社交" }
        if cat.contains("games") { return "游戏" }
        if cat.contains("utilities") { return "实用工具" }
        return "文件夹"
    }

    // MARK: - Finder & Dock Actions (Observed AppleScript from __cstring)

    public func launchApp(_ app: LaunchpadApp) {
        NSWorkspace.shared.openApplication(at: app.url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }

    public func revealInFinder(_ app: LaunchpadApp) {
        NSWorkspace.shared.activateFileViewerSelecting([app.url])
    }

    public func showFinderGetInfo(_ app: LaunchpadApp) {
        let scriptSource = """
        set appPath to POSIX file "\(app.url.path)" as alias
        tell application "Finder"
            activate
            open information window of appPath
        end tell
        """
        if let script = NSAppleScript(source: scriptSource) {
            var err: NSDictionary?
            script.executeAndReturnError(&err)
        } else {
            revealInFinder(app)
        }
    }

    /// Checks if `url` is already present in `com.apple.dock` `persistent-apps` (`0x100073a5c`–`0x100073e7c`)
    public static func isAppInDock(_ url: URL) -> Bool {
        let targetStr = url.standardizedFileURL.absoluteString
        guard let persistentApps = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] else {
            return false
        }
        for item in persistentApps {
            guard let tileData = item["tile-data"] as? [String: Any],
                  let fileData = tileData["file-data"] as? [String: Any],
                  let cfURLString = fileData["_CFURLString"] as? String,
                  let itemURL = URL(string: cfURLString) else {
                continue
            }
            if itemURL.standardizedFileURL.absoluteString == targetStr {
                return true
            }
        }
        return false
    }

    /// Adds `url` to `com.apple.dock` `persistent-apps` (`0x100073e80`–`0x1000744ac`)
    public static func addAppURLToDock(_ url: URL) {
        guard !isAppInDock(url) else { return }
        guard var persistentApps = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] else {
            return
        }
        let targetStr = url.standardizedFileURL.absoluteString
        let tileEntry: [String: Any] = [
            "tile-type": "file-tile",
            "tile-data": [
                "file-data": [
                    "_CFURLString": targetStr,
                    "_CFURLStringType": 15
                ]
            ]
        ]
        let mainBundleStr = Bundle.main.bundleURL.standardizedFileURL.absoluteString
        if targetStr == mainBundleStr {
            let insertIndex = persistentApps.isEmpty ? 0 : 1
            persistentApps.insert(tileEntry, at: min(insertIndex, persistentApps.count))
        } else {
            persistentApps.append(tileEntry)
        }
        CFPreferencesSetAppValue("persistent-apps" as CFString, persistentApps as CFArray, "com.apple.dock" as CFString)
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        restartDockProcess()
    }

    /// Removes `url` from `com.apple.dock` `persistent-apps`
    public static func removeAppURLFromDock(_ url: URL) {
        let targetStr = url.standardizedFileURL.absoluteString
        guard let persistentApps = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] else {
            return
        }
        let filtered = persistentApps.filter { item in
            guard let tileData = item["tile-data"] as? [String: Any],
                  let fileData = tileData["file-data"] as? [String: Any],
                  let cfURLString = fileData["_CFURLString"] as? String,
                  let itemURL = URL(string: cfURLString) else {
                return true
            }
            return itemURL.standardizedFileURL.absoluteString != targetStr
        }
        guard filtered.count != persistentApps.count else { return }
        CFPreferencesSetAppValue("persistent-apps" as CFString, filtered as CFArray, "com.apple.dock" as CFString)
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        restartDockProcess()
    }

    /// Restarts Dock via `/usr/bin/killall Dock` (`0x100074128`–`0x1000741bc`)
    private static func restartDockProcess() {
        let killDock = Process()
        killDock.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        killDock.arguments = ["Dock"]
        try? killDock.run()
    }

    public func addAppToDock(_ app: LaunchpadApp) {
        Self.addAppURLToDock(app.url)
    }

    // MARK: - NativeDataManager (Import from System Launchpad DB or Original LaunchOS DB)

    public func importFromExistingLaunchOSDatabaseIfAvailable(completion: @escaping (Result<(Int, Int), Error>) -> Void) {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/LaunchOS/LaunchOS.sqlite")
        startLayoutImport(load: { try OriginalDatabaseImporter.load(from: url) }, completion: completion)
    }

    public func cancelImport() { importJob.cancel() }

    private func startLayoutImport(load: @escaping () throws -> DatabaseLayoutImport,
                                   completion: @escaping (Result<(Int, Int), Error>) -> Void) {
        guard !isImporting else {
            completion(.failure(DatabaseImportError.invalid("已有导入任务正在进行。")))
            return
        }
        LaunchpadDragSession.shared.cancelDrag()
        let recovery = makeBackupDocument()
        let revision = layoutRevision
        let sourceState = sources
        let settings = recovery.data.setting
        isImporting = true
        scanGeneration &+= 1
        importJob.start(work: {
            let result = try load()
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("LaunchOSReplica/ImportRecovery", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try BackupCodec.encode(recovery).write(to: directory.appendingPathComponent("before-import-\(UUID().uuidString).launchos"), options: .atomic)
            return result
        }) { [weak self] result in
            guard let self else { return }
            defer { self.isImporting = false; self.resumeDeferredScan() }
            do {
                let imported = try result.get()
                let state = AppState.shared
                guard self.layoutRevision == revision, self.sources == sourceState,
                      state.columnsPerPage == settings.columns, state.rowsPerPage == settings.rows,
                      state.browsingStyle.rawValue == settings.browsingStyle,
                      !self.dragLayout.isActive else {
                    throw DatabaseImportError.invalid("导入期间布局、来源或设置已变化，请重新导入。")
                }
                try self.commitImportedLayout(groups: imported.groups, hidden: imported.hidden)
                if imported.unresolvedCount > 0 {
                    self.showStatusToast("部分导入：\(imported.unresolvedCount) 个应用无法匹配。", duration: 8)
                }
                completion(.success((imported.groups.reduce(0) { $0 + $1.apps.count } + imported.hidden.count,
                                     imported.groups.filter(\.isFolder).count)))
            } catch { completion(.failure(error)) }
        }
    }

    private func commitImportedLayout(groups: [LaunchpadGroup], hidden: [LaunchpadApp]) throws {
        let normalized = normalizePagesAndOrders(groups)
        let context = PersistenceController.shared.viewContext
        try LayoutStore.commit(groups: normalized, hidden: hidden, to: context)
        scanGeneration &+= 1
        layoutRevision &+= 1
        allGroups = normalized
        hiddenApps = hidden
        AppState.shared.hiddenAppCount = hidden.count
        reconciler = LayoutReconciler()
        applyFilterAndSort()
    }

    public func importSystemLaunchpadData(completion: @escaping (Result<(Int, Int), Error>) -> Void) {
        let sourceSnapshot = sources
        let allowlist = coreServicesAllowlist
        startLayoutImport(load: {
            let length = confstr(_CS_DARWIN_USER_DIR, nil, 0)
            guard length > 0 else { throw SystemLaunchpadImportError.unreadable("无法确定系统用户目录。") }
            var buffer = [CChar](repeating: 0, count: length)
            confstr(_CS_DARWIN_USER_DIR, &buffer, length)
            let database = URL(fileURLWithPath: String(cString: buffer))
                .appendingPathComponent("com.apple.dock.launchpad/db/db")
            let scan = ApplicationScanner.scan(sources: sourceSnapshot, allowlist: allowlist)
            let imported = try SystemLaunchpadImporter.load(from: database, availableApps: Array(scan.apps.values))
            return DatabaseLayoutImport(groups: imported.groups, hidden: [], unresolvedCount: imported.unresolvedBundleIDs.count)
        }, completion: completion)
    }

    private func saveImportRecovery() throws {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LaunchOSReplica/ImportRecovery", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try exportBackup(to: directory.appendingPathComponent("before-import-\(UUID().uuidString).launchos"))
    }


    // MARK: - BackupManager (.launchos Import / Export)

    public func exportBackup(to url: URL) throws {
        try BackupCodec.encode(makeBackupDocument()).write(to: url, options: .atomic)
    }

    private func makeBackupDocument() -> LaunchOSBackupDocument {
        let state = AppState.shared
        let setting = LaunchOSBackupDocument.Setting(
            columns: state.columnsPerPage,
            rows: state.rowsPerPage,
            browsingStyle: state.browsingStyle.rawValue
        )

        var groupRecords: [LaunchOSBackupDocument.GroupRecord] = []
        var appRecords: [LaunchOSBackupDocument.AppRecord] = []

        for grp in allGroups {
            groupRecords.append(
                LaunchOSBackupDocument.GroupRecord(
                    id: grp.id,
                    name: grp.name,
                    order: grp.order,
                    isFolder: grp.isFolder,
                    page: grp.page
                )
            )
            for (idx, app) in grp.apps.enumerated() {
                appRecords.append(
                    LaunchOSBackupDocument.AppRecord(
                        id: app.id,
                        groupId: grp.id,
                        bundleId: app.bundleId,
                        bundleName: app.bundleName,
                        version: app.version,
                        build: app.build,
                        name: app.name,
                        order: idx,
                        url: app.url.absoluteString,
                        alias: app.alias,
                        category: app.category,
                        hidden: false
                    )
                )
            }
        }

        for app in hiddenApps {
            appRecords.append(
                LaunchOSBackupDocument.AppRecord(
                    id: app.id,
                    groupId: "",
                    bundleId: app.bundleId,
                    bundleName: app.bundleName,
                    version: app.version,
                    build: app.build,
                    name: app.name,
                    order: 0,
                    url: app.url.absoluteString,
                    alias: app.alias,
                    category: app.category,
                    hidden: true
                )
            )
        }

        let sourceRecords = sources.map {
            LaunchOSBackupDocument.SourceRecord(id: $0.id, path: $0.path, type: $0.type.rawValue, enabled: $0.enabled)
        }

        let doc = LaunchOSBackupDocument(
            metadata: .init(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
                            buildVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development", exportDate: Date()),
            data: .init(setting: setting, apps: appRecords, groups: groupRecords, sources: sourceRecords)
        )

        return doc
    }

    public func importBackup(from url: URL) throws {
        guard !isImporting else { throw DatabaseImportError.invalid("请等待或取消当前导入。") }
        LaunchpadDragSession.shared.cancelDrag()

        let data = try Data(contentsOf: url)
        let validated = try BackupValidator.validate(BackupCodec.decode(data))
        let groups = LayoutNormalizer.normalize(validated.groups, capacity: validated.columns * validated.rows)
        try saveImportRecovery()
        let context = PersistenceController.shared.viewContext
        do {
            try LayoutStore.apply(groups: groups, hidden: validated.hiddenApps,
                sources: validated.sources, to: context)
            try context.save()
        } catch { context.rollback(); throw error }
        // Publish only after every record has been validated and the transaction has saved.
        scanGeneration &+= 1
        layoutRevision &+= 1
        allGroups = groups
        hiddenApps = validated.hiddenApps
        reconciler = LayoutReconciler()
        AppState.shared.hiddenAppCount = hiddenApps.count
        AppState.shared.columnsPerPage = validated.columns
        AppState.shared.rowsPerPage = validated.rows
        AppState.shared.browsingStyle = validated.browsingStyle
        loadSourcesFromCoreData(createDefaultsIfEmpty: false)
        applyFilterAndSort()
        scanApplications()
    }



}
