import Foundation

/// Answers with `operation`'s result, or throws `timeoutError` once `timeout` has passed, whichever comes first.
/// The operation runs in its own task that is cancelled on timeout, but the caller does not wait for it:
/// PostgresNIO ignores cancellation once a query is written, and a structured task group would wait for it.
func withTimeout<Value: Sendable>(
    _ timeout: Duration,
    throwing timeoutError: any Error,
    _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        let race = Race(continuation)
        let work = Task {
            do {
                race.finish(.success(try await operation()))
            } catch {
                race.finish(.failure(error))
            }
        }
        Task {
            try? await Task.sleep(for: timeout)
            if race.finish(.failure(timeoutError)) {
                work.cancel()
            }
        }
    }
}

/// Resumes its continuation for the first result only.
private final class Race<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?

    init(_ continuation: CheckedContinuation<Value, any Error>) {
        self.continuation = continuation
    }

    /// Returns whether this result was the first one.
    @discardableResult
    func finish(_ result: Result<Value, any Error>) -> Bool {
        let pending = lock.withLock { () -> CheckedContinuation<Value, any Error>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
        return pending != nil
    }
}
