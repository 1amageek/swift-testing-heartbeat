#if canImport(os)
import os
#else
import Synchronization
#endif

/// Counts failing issues recorded while a `HeartbeatTrait` scope is active.
///
/// Swift Testing may invoke issue handlers from any thread, so the count is
/// guarded by a lock. Darwin uses `OSAllocatedUnfairLock` because the package
/// supports macOS 13, where `Synchronization.Mutex` is unavailable; other
/// platforms use `Mutex`. Both provide the same exclusive read/increment contract.
final class FailureIssueCounter: Sendable {

#if canImport(os)
    private let storage = OSAllocatedUnfairLock(initialState: 0)
#else
    private let storage = Mutex(0)
#endif

    var count: Int {
        storage.withLock { $0 }
    }

    func increment() {
        storage.withLock { $0 += 1 }
    }
}
