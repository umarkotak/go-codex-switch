import Foundation

/// Runs one refresh at a time. A caller that arrives while one runs waits for it instead of starting another.
/// With `fresh`, the caller also needs state newer than its own request (for example right after a switch), so
/// one more run follows the current one.
@MainActor
final class SerialRefresh {
    private var running: Task<Void, Never>?
    private var runAgain = false

    var isRunning: Bool { self.running != nil }

    func run(fresh: Bool = false, _ work: @escaping @MainActor () async -> Void) async {
        if let running {
            if fresh { self.runAgain = true }
            await running.value
            return
        }
        // Cleared here, before the task starts, so a fresh request made while the task is still pending is kept.
        self.runAgain = false
        let task = Task { @MainActor in
            await work()
            while self.runAgain {
                self.runAgain = false
                await work()
            }
            self.running = nil
        }
        self.running = task
        await task.value
    }
}

/// A lock for async code on the main actor: holders run one after another, in arrival order.
@MainActor
final class AsyncLock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        if self.isLocked {
            await withCheckedContinuation { self.waiters.append($0) }
        } else {
            self.isLocked = true
        }
        defer {
            if self.waiters.isEmpty {
                self.isLocked = false
            } else {
                self.waiters.removeFirst().resume()
            }
        }
        return try await body()
    }
}
