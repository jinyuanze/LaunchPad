import Foundation
import Darwin

/// Conservative ownership hints for the replica. A matching name is not proof of ownership.
public enum UninstallMatchConfidence: String, Hashable {
    case application
    case bundleIdentifier
    case nameOnly
    case sharedContainer

    public var selectedByDefault: Bool {
        self == .application || self == .bundleIdentifier
    }

    public var explanation: String {
        switch self {
        case .application: return "应用程序本体"
        case .bundleIdentifier: return "应用标识与已知数据路径匹配"
        case .nameOnly: return "仅名称匹配，请核实归属后选择"
        case .sharedContainer: return "可能为共享数据，默认保留"
        }
    }
}

enum UninstallCandidateMatcher {
    static func confidence(entry: String, subdirectory: String, bundleID: String,
                           names: [String]) -> UninstallMatchConfidence? {
        let entry = entry.lowercased()
        let bundleID = bundleID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let names = names.map { $0.lowercased() }.filter { $0.count >= 3 }
        let identifierIsUsable = bundleID.contains(".") && !bundleID.contains("/")
        let isExactID = identifierIsUsable && entry == bundleID
        let isKnownIDFile: Bool
        switch subdirectory {
        case "Preferences":
            isKnownIDFile = identifierIsUsable && entry == bundleID + ".plist"
        case "Preferences/ByHost":
            let prefix = bundleID + "."
            if identifierIsUsable, entry.hasPrefix(prefix), entry.hasSuffix(".plist") {
                let host = String(entry.dropFirst(prefix.count).dropLast(".plist".count))
                isKnownIDFile = UUID(uuidString: host) != nil
            } else {
                isKnownIDFile = false
            }
        case "Saved Application State":
            isKnownIDFile = identifierIsUsable && entry == bundleID + ".savedstate"
        default:
            isKnownIDFile = false
        }
        let isName = names.contains(entry)

        // Never infer sole ownership of Group Containers / Application Scripts.
        if subdirectory == "Group Containers" || subdirectory == "Application Scripts" {
            let sharedSuffix = identifierIsUsable && entry.hasSuffix("." + bundleID)
            return isExactID || isName || sharedSuffix ? .sharedContainer : nil
        }
        if isExactID || isKnownIDFile { return .bundleIdentifier }
        if isName { return .nameOnly }
        return nil
    }
}

struct UninstallScanToken {
    private(set) var requestID: UUID?
    private(set) var applicationID: String?

    mutating func begin(applicationID: String) -> UUID {
        let requestID = UUID()
        self.requestID = requestID
        self.applicationID = applicationID
        return requestID
    }

    func accepts(_ requestID: UUID, applicationID: String) -> Bool {
        self.requestID == requestID && self.applicationID == applicationID
    }

    mutating func cancel() {
        requestID = nil
        applicationID = nil
    }
}

struct UninstallFileOperations {
    var exists: (URL) -> Bool
    var moveToTrash: (URL) throws -> Void

    static let live = UninstallFileOperations(
        exists: { url in
            var info = stat()
            if lstat(url.path, &info) == 0 { return true }
            // Permission failures are not proof of deletion. lstat also sees a dangling symlink.
            return errno != ENOENT && errno != ENOTDIR
        },
        moveToTrash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    )
}

struct UninstallExecutionResult {
    struct Failure {
        var path: String
        var message: String
    }
    var removedPaths: [String]
    var failures: [Failure]
    var removedApplication: Bool
    var succeeded: Bool { failures.isEmpty && !removedPaths.isEmpty }
}

enum UninstallExecutor {
    static func perform(paths: [String], applicationURL: URL,
                        operations: UninstallFileOperations) -> UninstallExecutionResult {
        let paths = Array(Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }))
            .sorted { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }
        // Selecting both a parent and its child should not attempt to trash the child twice.
        var roots: [String] = []
        for path in paths where !roots.contains(where: { path.hasPrefix($0 + "/") }) {
            roots.append(path)
        }
        let appPath = applicationURL.standardizedFileURL.path
        var result = UninstallExecutionResult(removedPaths: [], failures: [], removedApplication: false)
        for path in roots {
            let url = URL(fileURLWithPath: path)
            do {
                if operations.exists(url) { try operations.moveToTrash(url) }
                if operations.exists(url) {
                    result.failures.append(.init(path: path, message: "操作完成后文件仍存在"))
                } else {
                    result.removedPaths.append(path)
                }
            } catch {
                // File operations can report a late error after the source has moved.
                // The source state remains the authority for whether removal completed.
                if operations.exists(url) {
                    result.failures.append(.init(path: path, message: error.localizedDescription))
                } else {
                    result.removedPaths.append(path)
                }
            }
        }
        result.removedApplication = paths.contains(appPath)
            && result.removedPaths.contains(where: { appPath == $0 || appPath.hasPrefix($0 + "/") })
            && !operations.exists(applicationURL)
        return result
    }
}
