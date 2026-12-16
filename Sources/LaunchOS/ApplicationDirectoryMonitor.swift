import Foundation
import CoreServices

public final class FinderMonitor {
    public static let shared = FinderMonitor()
    private var stream: FSEventStreamRef?
    private var watchedPaths: [String] = []
    private lazy var coalescer = ScanEventCoalescer {
        ApplicationManager.shared.scanApplications()
    }
    private init() {}

    public func startWatching(paths: [String]) {
        dispatchPrecondition(condition: .onQueue(.main))
        let paths = Array(Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })).sorted()
        guard paths != watchedPaths || stream == nil else { return }
        stopWatching()
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FinderMonitor>.fromOpaque(info).takeUnretainedValue().coalescer.schedule()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else { return }
        FSEventStreamSetDispatchQueue(created, DispatchQueue.main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created); return
        }
        stream = created
        watchedPaths = paths
    }
    public func stopWatching() {
        coalescer.cancel()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        watchedPaths = []
    }
}
