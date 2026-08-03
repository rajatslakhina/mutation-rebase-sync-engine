
public enum SyncError: Error, Sendable, Equatable {
    /// The pending log hit its ceiling. Surfaced rather than swallowed: an app
    /// that has been offline long enough to fill its write-ahead log needs to
    /// tell the user, not quietly discard their work or grow without bound.
    case logAtCapacity(pending: Int, capacity: Int)
    case transportFailed(String)
}

/// Durable, ordered storage for the mutation log.
///
/// A protocol rather than a concrete type so the engine is testable against an
/// in-memory store while a real app backs it with SwiftData, Core Data or a
/// file-backed WAL. Nothing above this seam knows which one it got.
public protocol MutationLogStore: Sendable {
    /// Appends in authoring order. Throws when the pending ceiling is reached.
    func append(_ mutation: Mutation) async throws
    /// All entries, oldest first, including resolved and quarantined ones.
    func all() async -> [Mutation]
    /// Entries still awaiting confirmation, in authoring order.
    func pending() async -> [Mutation]
    /// Replaces the whole log with `entries`, preserving order. Used after a
    /// rebase or coalescing pass rewrites the pending region.
    func replaceAll(with entries: [Mutation]) async
    /// Drops resolved entries at or below `cursor`; quarantined entries are kept
    /// so they stay inspectable. Returns how many were removed.
    @discardableResult
    func compactResolved(upTo cursor: SyncCursor) async -> Int
}

/// Reference in-memory implementation. `actor` isolation gives the log a single
/// writer, which is what lets the reconciler treat read-modify-write sequences
/// on it as atomic.
public actor InMemoryMutationLogStore: MutationLogStore {
    private var entries: [Mutation] = []
    private let capacity: Int

    /// - Parameter capacity: maximum number of *pending* entries. Non-positive
    ///   values are clamped to 1 rather than trapping or disabling the ceiling.
    public init(capacity: Int = 500) {
        self.capacity = max(1, capacity)
    }

    public func append(_ mutation: Mutation) async throws {
        let pendingCount = entries.reduce(into: 0) { $0 += $1.lifecycle.isPending ? 1 : 0 }
        guard pendingCount < capacity else {
            throw SyncError.logAtCapacity(pending: pendingCount, capacity: capacity)
        }
        entries.append(mutation)
    }

    public func all() async -> [Mutation] { entries }

    public func pending() async -> [Mutation] { entries.filter { $0.lifecycle.isPending } }

    public func replaceAll(with newEntries: [Mutation]) async { entries = newEntries }

    @discardableResult
    public func compactResolved(upTo cursor: SyncCursor) async -> Int {
        let before = entries.count
        entries.removeAll { entry in
            entry.lifecycle == .resolved && entry.baseCursor <= cursor
        }
        return before - entries.count
    }
}
