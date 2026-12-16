import Foundation
import AppKit
import SwiftUI

public enum UninstallCategory: String, CaseIterable, Identifiable {
    case application = "Application"
    case support = "Application Support"
    case caches = "Caches"
    case preferences = "Preferences"
    case containers = "Containers & Sandbox"
    case logs = "Logs & Crash Reports"
    case savedState = "Saved Application State"
    case launchAgents = "Launch Agents & Daemons"
    case other = "Other Data"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .application: return "应用程序本体"
        case .support: return "应用支持文件 (Application Support)"
        case .caches: return "缓存文件 (Caches)"
        case .preferences: return "偏好设置 (Preferences)"
        case .containers: return "沙盒容器 (Containers)"
        case .logs: return "日志与崩溃报告 (Logs)"
        case .savedState: return "保存的窗口状态 (Saved State)"
        case .launchAgents: return "启动项与守护进程 (LaunchAgents)"
        case .other: return "其他关联数据 (WebKit / Scripts)"
        }
    }

    public var iconName: String {
        switch self {
        case .application: return "app.fill"
        case .support: return "folder.fill.badge.gearshape"
        case .caches: return "internaldrive.fill"
        case .preferences: return "slider.horizontal.3"
        case .containers: return "shippingbox.fill"
        case .logs: return "doc.text.fill"
        case .savedState: return "macwindow"
        case .launchAgents: return "bolt.horizontal.fill"
        case .other: return "doc.fill"
        }
    }
}

public struct UninstallItem: Identifiable, Hashable {
    public let id: UUID
    public let path: String
    public let category: UninstallCategory
    public let sizeBytes: Int64
    public let confidence: UninstallMatchConfidence
    public var isSelected: Bool

    public init(path: String, category: UninstallCategory, sizeBytes: Int64,
                isSelected: Bool? = nil, confidence: UninstallMatchConfidence = .nameOnly) {
        self.id = UUID()
        self.path = path
        self.category = category
        self.sizeBytes = sizeBytes
        self.confidence = confidence
        self.isSelected = isSelected ?? confidence.selectedByDefault
    }

    public var displayName: String {
        (path as NSString).lastPathComponent
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

/// Replicates `AppUninstallManager` from LaunchOS binary (`AppUninstallManager.swift`)
public final class AppUninstallManager: ObservableObject {
    public static let shared = AppUninstallManager()

    @Published public private(set) var targetApp: LaunchpadApp?
    @Published public var items: [UninstallItem] = []
    @Published public private(set) var isScanning: Bool = false
    @Published public private(set) var isUninstalling: Bool = false
    @Published public var errorMessage: String?

    private var scanToken = UninstallScanToken()
    private var completedScanID: UUID?
    private let scanner: (LaunchpadApp) -> [UninstallItem]
    private let fileOperations: UninstallFileOperations
    private let removeRecord: (LaunchpadApp) -> Void
    private let prepareApplicationRemoval: (LaunchpadApp) -> Bool

    init(scanner: @escaping (LaunchpadApp) -> [UninstallItem] = AppUninstallManager.scanItems,
         fileOperations: UninstallFileOperations = .live,
         removeRecord: @escaping (LaunchpadApp) -> Void = { ApplicationManager.shared.removeAppRecord($0) },
         prepareApplicationRemoval: @escaping (LaunchpadApp) -> Bool = { app in
             let running = NSWorkspace.shared.runningApplications.filter {
                 $0.bundleURL?.standardizedFileURL == app.url.standardizedFileURL && !$0.isTerminated
             }
             // A termination request is asynchronous. Do not remove files while the app is still running,
             // and never force-terminate a process with potentially unsaved work.
             for process in running { _ = process.terminate() }
             return running.isEmpty
         }) {
        self.scanner = scanner
        self.fileOperations = fileOperations
        self.removeRecord = removeRecord
        self.prepareApplicationRemoval = prepareApplicationRemoval
    }

    public var totalSelectedBytes: Int64 {
        items.filter(\.isSelected).reduce(0) { $0 + $1.sizeBytes }
    }

    public var formattedTotalSelectedSize: String {
        ByteCountFormatter.string(fromByteCount: totalSelectedBytes, countStyle: .file)
    }

    public func scanRelatedFiles(for app: LaunchpadApp) {
        guard !isUninstalling else { return }
        let requestID = scanToken.begin(applicationID: app.id)
        completedScanID = nil
        targetApp = app
        isScanning = true
        errorMessage = nil
        items = []

        let scanner = self.scanner
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = scanner(app)
            DispatchQueue.main.async {
                guard let self = self,
                      self.scanToken.accepts(requestID, applicationID: app.id),
                      self.targetApp?.id == app.id,
                      self.targetApp?.url == app.url else { return }
                self.items = found.sorted {
                    if $0.category == $1.category { return $0.sizeBytes > $1.sizeBytes }
                    return $0.category.rawValue < $1.category.rawValue
                }
                self.completedScanID = requestID
                self.isScanning = false
            }
        }
    }

    public func cancelScan() {
        scanToken.cancel()
        completedScanID = nil
        isScanning = false
        if !isUninstalling {
            targetApp = nil
            items = []
        }
    }

    private static func scanItems(for app: LaunchpadApp) -> [UninstallItem] {
        let fm = FileManager.default
        let appPath = app.url.path
        let bundleId = app.bundleId.lowercased()
        let appName = app.name.lowercased()
        let rawBundleName = app.bundleName.lowercased()

        var found: [UninstallItem] = []
        var seenPaths = Set<String>()

        func addPath(_ path: String, category: UninstallCategory, confidence: UninstallMatchConfidence) {
            let standardized = (path as NSString).standardizingPath
            guard !seenPaths.contains(standardized), fm.fileExists(atPath: standardized) else { return }
            seenPaths.insert(standardized)
            let size = calculateDirectorySize(standardized)
            found.append(UninstallItem(path: standardized, category: category, sizeBytes: size, confidence: confidence))
        }

        // 1. Main Application Bundle
        addPath(appPath, category: .application, confidence: .application)

        // 2. Scan ~/Library and /Library directories discovered in binary __cstring
        let homeLib = (NSHomeDirectory() as NSString).appendingPathComponent("Library")
        let sysLib = "/Library"

        let searchSpec: [(String, UninstallCategory)] = [
            ("Application Support", .support),
            ("Caches", .caches),
            ("Preferences", .preferences),
            ("Preferences/ByHost", .preferences),
            ("Containers", .containers),
            ("Group Containers", .containers),
            ("HTTPStorages", .caches),
            ("Saved Application State", .savedState),
            ("Logs", .logs),
            ("Logs/DiagnosticReports", .logs),
            ("CrashReporter", .logs),
            ("WebKit", .other),
            ("Application Scripts", .other),
            ("LaunchAgents", .launchAgents),
            ("LaunchDaemons", .launchAgents)
        ]

        for root in [homeLib, sysLib] {
            for (subDir, category) in searchSpec {
                let dirPath = (root as NSString).appendingPathComponent(subDir)
                guard let entries = try? fm.contentsOfDirectory(atPath: dirPath) else { continue }
                for entry in entries {
                    if let confidence = UninstallCandidateMatcher.confidence(
                        entry: entry, subdirectory: subDir, bundleID: bundleId, names: [appName, rawBundleName]
                    ) {
                        let fullPath = (dirPath as NSString).appendingPathComponent(entry)
                        addPath(fullPath, category: category, confidence: confidence)
                    }
                }
            }
        }

        return found
    }

    public func toggleSelection(for itemID: UUID) {
        guard !isScanning && !isUninstalling else { return }
        if let idx = items.firstIndex(where: { $0.id == itemID }) {
            items[idx].isSelected.toggle()
        }
    }

    public func performUninstall(completion: @escaping (Bool) -> Void) {
        guard !isScanning, !isUninstalling, let app = targetApp,
              let completedScanID = completedScanID,
              scanToken.accepts(completedScanID, applicationID: app.id) else {
            completion(false)
            return
        }
        let selectedPaths = items.filter(\.isSelected).map(\.path)
        guard !selectedPaths.isEmpty else {
            completion(false)
            return
        }
        let removesApplication = selectedPaths.contains { URL(fileURLWithPath: $0).standardizedFileURL == app.url.standardizedFileURL }
        if removesApplication && !prepareApplicationRemoval(app) {
            errorMessage = "已请求应用退出。请先保存工作并退出应用，再重试移至废纸篓。"
            completion(false)
            return
        }
        errorMessage = nil
        isUninstalling = true
        let operations = fileOperations
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = UninstallExecutor.perform(paths: selectedPaths, applicationURL: app.url, operations: operations)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isUninstalling = false
                if result.removedApplication { self.removeRecord(app) }
                self.items.removeAll { item in
                    result.removedPaths.contains { item.path == $0 || item.path.hasPrefix($0 + "/") }
                }
                if !result.failures.isEmpty {
                    self.errorMessage = "以下文件未能移至废纸篓：\n" + result.failures.map {
                        "\($0.path)：\($0.message)"
                    }.joined(separator: "\n")
                }
                completion(result.succeeded)
            }
        }
    }

    private static func calculateDirectorySize(_ path: String) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: path)
            return (attrs?[.size] as? Int64) ?? 0
        }

        let url = URL(fileURLWithPath: path)
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles],
            errorHandler: nil
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
               values.isDirectory != true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}

/// Replicates `UninstallWindowController` & `UninstallContentView`
public final class UninstallWindowController: NSWindowController, NSWindowDelegate {
    public static let shared = UninstallWindowController()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 480),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "卸载应用程序"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: UninstallContentView(onClose: { [weak self] in
            self?.window?.close()
        }))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func present(for app: LaunchpadApp) {
        guard !AppUninstallManager.shared.isUninstalling else { return }
        AppUninstallManager.shared.scanRelatedFiles(for: app)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        AppUninstallManager.shared.cancelScan()
    }
}

public struct UninstallContentView: View {
    @ObservedObject var manager = AppUninstallManager.shared
    var onClose: () -> Void

    public var body: some View {
        VStack(spacing: 0) {
            if let app = manager.targetApp {
                HStack(spacing: 16) {
                    Image(nsImage: AppIconRepository.shared.icon(for: app))
                        .resizable()
                        .frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("彻底卸载 \(app.displayName)")
                            .font(.title2.bold())
                        Text(app.bundleId.isEmpty ? app.url.path : app.bundleId)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("已选中关联文件总大小：\(manager.formattedTotalSelectedSize)")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.accentColor)
                    }
                    Spacer()
                }
                .padding(20)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
            }

            Divider()

            if manager.isScanning {
                VStack(spacing: 12) {
                    Spacer()
                    ProgressView()
                    Text("正在深度扫描关联的缓存、偏好设置与沙盒容器文件...")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(UninstallCategory.allCases) { category in
                        let catItems = manager.items.filter { $0.category == category }
                        if !catItems.isEmpty {
                            Section(header: Label(category.localizedTitle, systemImage: category.iconName).font(.subheadline.bold())) {
                                ForEach(catItems) { item in
                                    HStack(spacing: 10) {
                                        Toggle("", isOn: Binding(
                                            get: { item.isSelected },
                                            set: { _ in manager.toggleSelection(for: item.id) }
                                        ))
                                        .labelsHidden()

                                        Image(nsImage: NSWorkspace.shared.icon(forFile: item.path))
                                            .resizable()
                                            .frame(width: 22, height: 22)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.displayName)
                                                .font(.body.weight(.medium))
                                                .lineLimit(1)
                                            Text(item.path)
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Text(item.confidence.explanation)
                                                .font(.caption2)
                                                .foregroundColor(item.confidence.selectedByDefault ? .secondary : .orange)
                                        }

                                        Spacer()

                                        Text(item.formattedSize)
                                            .font(.caption.monospacedDigit())
                                            .foregroundColor(.secondary)

                                        Button {
                                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                                        } label: {
                                            Image(systemName: "magnifyingglass.circle")
                                                .foregroundColor(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .help("在访达中显示")
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .disabled(manager.isUninstalling)
            }

            if let errorMessage = manager.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
            }

            Divider()

            HStack {
                Button("全选") {
                    for idx in manager.items.indices {
                        manager.items[idx].isSelected = true
                    }
                }
                .disabled(manager.isScanning || manager.isUninstalling)
                Button("仅选残留项") {
                    for idx in manager.items.indices {
                        manager.items[idx].isSelected = (manager.items[idx].category != .application)
                    }
                }
                .disabled(manager.isScanning || manager.isUninstalling)
                Spacer()
                Button("取消") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(manager.isUninstalling)

                Button("移至废纸篓 (\(manager.formattedTotalSelectedSize))") {
                    manager.performUninstall { succeeded in
                        if succeeded { onClose() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(manager.isScanning || manager.isUninstalling || manager.items.filter(\.isSelected).isEmpty)
            }
            .padding(16)
        }
        .frame(minWidth: 580, minHeight: 460)
    }
}
