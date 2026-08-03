
public enum SyncError: Error, Sendable, Equatable {
    /// The pending log hit its ceiling. Surfaced rather than swallowed: an app
    /// that has been offline long enough to fill its write-ahead log needs to
    /// tell the user, not quietly discard their work or grow without bound.
    case logAtCapacity(pending: Int, capacity: Int)
    case transportFailed(String)
}

/// The before/after pair from one atomic log update, so a caller can report
/// exactly what changed without re-reading (and racing) the log.
public struct LogUpdate: Sendable, Equatable {
    public let before: [Mutation]
    public let after: [Mutation]

    public init(before: [Mutation], after: [Mutation]) {
        self.before = before
        self.after = after
    }

    /// Entries present before the update and absent after it.
    public var removed: [MutationID] {
        let survivors = Set(after.map(\.id))
        return before.compactMap { survivors.contains($0.id) ? nil : $0.id }
    }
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
    /// Applies `transform` to the whole log **atomically**.
    ///
    /// This exists instead of a `read` + `replaceAll` pair, and the difference
    /// is not stylistic. `let x = await store.all()` followed by
    /// `await store.replaceAll(with: f(x))` suspends in the middle: an actor is
    /// reentrant across `await`, so a concurrent `enqueue` can append between
    /// the two calls and then be silently overwritten by the stale snapshot —
    /// a user edit that vanishes with no error anywhere. Doing the transform
    /// inside the store's own isolation domain closes that window.
    @discardableResult
    func update(_ transform: @Sendable ([Mutation]) -> [Mutation]) async -> LogUpdate

    /// Replaces the whole log wholesale. Intended for tests and for restoring a
    /// persisted log at launch; the engine always goes through `update`.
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

    @discardableResult
    public func update(_ transform: @Sendable ([Mutation]) -> [Mutation]) async -> LogUpdate {
        let before = entries
        entries = transform(entries)
        return LogUpdate(before: before, after: entries)
    }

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
