import Foundation

/// Work receives immutable snapshots. Delivery/commit and cancellation run on the main queue.
final class BackgroundImportJob<Value> {
    private let queue = DispatchQueue(label: "app.launchos.replica.import", qos: .userInitiated)
    private var generation = 0
    private var completion: ((Result<Value, Error>) -> Void)?
    var isRunning: Bool { completion != nil }

    func start(work: @escaping () throws -> Value, completion: @escaping (Result<Value, Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isRunning else {
            completion(.failure(DatabaseImportError.invalid("已有导入任务正在进行。")))
            return
        }
        generation &+= 1
        let token = generation
        self.completion = completion
        queue.async { [weak self] in
            let result = Result { try work() }
            DispatchQueue.main.async {
                guard let self, self.generation == token, let completion = self.completion else { return }
                self.completion = nil
                completion(result)
            }
        }
    }

    func cancel() {
        dispatchPrecondition(condition: .onQueue(.main))
        generation &+= 1
        let callback = completion
        completion = nil
        callback?(.failure(DatabaseImportError.invalid("导入已取消，当前布局未被替换。")))
    }
}
