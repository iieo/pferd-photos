import Photos
import Synchronization

/// Connects a PhotoKit request with task cancellation and lets its result through exactly once.
nonisolated final class RequestBox: Sendable {
    private struct State {
        var id: PHImageRequestID?
        var isCancelled = false
        var isFinished = false
    }

    private let state = Mutex(State())

    func set(_ id: PHImageRequestID) {
        let cancelNow = state.withLock {
            $0.id = id
            return $0.isCancelled
        }
        if cancelNow { PHImageManager.default().cancelImageRequest(id) }
    }

    /// PhotoKit still calls the result handler after a cancellation, so nothing is resumed here.
    func cancel() {
        let id = state.withLock {
            $0.isCancelled = true
            return $0.id
        }
        if let id { PHImageManager.default().cancelImageRequest(id) }
    }

    func finish(_ body: () -> Void) {
        let isFirst = state.withLock {
            defer { $0.isFinished = true }
            return !$0.isFinished
        }
        if isFirst { body() }
    }
}
