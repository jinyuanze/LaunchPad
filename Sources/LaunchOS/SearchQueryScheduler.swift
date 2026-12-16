import Foundation

enum SearchQuery {
    static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "").lowercased()
    }
}

/// Owned by the main queue. Cancellation also invalidates already queued callbacks.
final class SearchQueryScheduler {
    private var generation = 0
    private var work: DispatchWorkItem?
    private var pending: String?
    private(set) var committed = ""
    private let delay: TimeInterval
    private let publish: (String) -> Void

    init(delay: TimeInterval = 0.2, publish: @escaping (String) -> Void) {
        self.delay = delay
        self.publish = publish
    }

    func submit(_ value: String) {
        let query = SearchQuery.normalize(value)
        guard query != pending else { return }
        generation &+= 1
        work?.cancel()
        work = nil
        pending = nil
        guard query != committed else { return }
        pending = query
        if query.isEmpty { flush(); return }
        let token = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.flush()
        }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func flush() {
        generation &+= 1
        work?.cancel()
        work = nil
        guard let query = pending else { return }
        pending = nil
        committed = query
        publish(query)
    }
    deinit { work?.cancel() }
}
