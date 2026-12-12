import Foundation

/// One focused target. Taking a request transfers ownership to playback so focus loss
/// can no longer cancel it. Failed speculative requests fall back to a fresh load.
@MainActor
public final class PlaybackPrefetch<Key: Equatable, Value: Sendable> {
    private var pending: (key: Key, task: Task<Value, Error>)?

    public init() {}

    public func warm(_ key: Key, load: @escaping @Sendable () async throws -> Value) -> Task<Value, Error> {
        cancel()
        let task = Task { try await load() }
        pending = (key, task)
        return task
    }

    public func cancel() {
        pending?.task.cancel()
        pending = nil
    }

    public func take(_ key: Key, retry: @escaping @Sendable () async throws -> Value) -> Task<Value, Error>? {
        guard let pending, pending.key == key else { return nil }
        self.pending = nil
        return Task {
            try await withTaskCancellationHandler {
                do { return try await pending.task.value }
                catch {
                    try Task.checkCancellation()
                    return try await retry()
                }
            } onCancel: {
                pending.task.cancel()
            }
        }
    }
}
