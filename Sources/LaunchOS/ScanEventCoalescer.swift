import Foundation

/// Main-queue coalescer shared by recursive directory events and explicit rescan triggers.
final class ScanEventCoalescer {
    private var generation = 0
    private var pending: DispatchWorkItem?
    private let delay: TimeInterval
    private let action: () -> Void
    init(delay: TimeInterval = 0.5, action: @escaping () -> Void) {
        self.delay = delay
        self.action = action
    }
    func schedule() {
        dispatchPrecondition(condition: .onQueue(.main))
        cancel()
        let captured = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == captured else { return }
            self.pending = nil
            self.action()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    func cancel() { generation &+= 1; pending?.cancel(); pending = nil }
    deinit { pending?.cancel() }
}

