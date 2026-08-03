
/// A captured user *intent*, not a state snapshot.
///
/// This distinction is the reason rebase works at all. A snapshot-shaped
/// mutation ("the item is now exactly this") silently clobbers whatever the
/// server learned in the meantime. An intent-shaped mutation ("set the done
/// flag to true") can be replayed on top of newer canonical state and still mean
/// what the user meant.
public enum MutationKind: Sendable, Equatable, Codable {
    case create(id: ItemID, title: String)
    case setTitle(id: ItemID, title: String)
    case setDone(id: ItemID, isDone: Bool)
    case delete(id: ItemID)

    /// The entity this mutation acts on. Used by the rebaser to detect that the
    /// target disappeared underneath a pending write.
    public var targetID: ItemID {
        switch self {
        case let .create(id, _): return id
        case let .setTitle(id, _): return id
        case let .setDone(id, _): return id
        case let .delete(id): return id
        }
    }

    /// Whether two mutations are *superseding* — i.e. the later one makes the
    /// earlier one's effect entirely unobservable. Used by log coalescing.
    public func supersedes(_ other: MutationKind) -> Bool {
        guard targetID == other.targetID else { return false }
        switch (other, self) {
        case (.setTitle, .setTitle): return true
        case (.setDone, .setDone): return true
        default: return false
        }
    }

    public var label: String {
        switch self {
        case let .create(id, title): return "create \(id) \"\(title)\""
        case let .setTitle(id, title): return "title \(id) → \"\(title)\""
        case let .setDone(id, done): return "done \(id) → \(done)"
        case let .delete(id): return "delete \(id)"
        }
    }
}

/// Why a mutation was permanently removed from the log instead of being retried.
///
/// Quarantine is deliberately distinct from retry: a retry says "the network
/// failed", a quarantine says "this intent can no longer be expressed against
/// canonical state". Conflating the two produces a queue that either retries a
/// doomed write forever or silently drops a recoverable one.
public enum QuarantineReason: Sendable, Equatable, Codable {
    /// The entity was deleted on the server while this write was pending.
    case targetDeletedRemotely
    /// The server explicitly refused the payload (validation, permissions).
    case rejectedByServer(String)
    /// The mutation survived more rebases than the budget allows — the poison
    /// pill case. Without this ceiling a single un-appliable write blocks the
    /// queue behind it forever.
    case rebaseBudgetExhausted

    public var label: String {
        switch self {
        case .targetDeletedRemotely: return "target deleted remotely"
        case let .rejectedByServer(reason): return "server rejected: \(reason)"
        case .rebaseBudgetExhausted: return "rebase budget exhausted"
        }
    }
}

/// Where a mutation sits in its lifecycle.
///
/// `syncing` is load-bearing: a mutation in flight must never be coalesced or
/// rewritten, because the server may already have applied it and the client has
/// no way to know yet.
public enum MutationLifecycle: Sendable, Equatable, Codable {
    case queued
    case syncing
    case resolved
    case quarantined(QuarantineReason)

    public var isPending: Bool {
        switch self {
        case .queued, .syncing: return true
        case .resolved, .quarantined: return false
        }
    }

    /// Only untransmitted work may be rewritten. See `LogCompactor`.
    public var isSafeToRewrite: Bool {
        self == .queued
    }
}

/// One durable entry in the client's mutation log.
public struct Mutation: Sendable, Equatable, Codable, Identifiable {
    public let id: MutationID
    public let kind: MutationKind
    public let authoredAt: LogicalTime
    /// The cursor the client was at when the user expressed this intent. Kept
    /// for diagnosis and for ordering ties, not for correctness of the replay.
    public let baseCursor: SyncCursor
    public var lifecycle: MutationLifecycle
    /// How many times this entry has been replayed onto a newer base.
    public var rebaseCount: Int

    public init(
        id: MutationID = MutationID(),
        kind: MutationKind,
        authoredAt: LogicalTime,
        baseCursor: SyncCursor,
        lifecycle: MutationLifecycle = .queued,
        rebaseCount: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.authoredAt = authoredAt
        self.baseCursor = baseCursor
        self.lifecycle = lifecycle
        self.rebaseCount = rebaseCount
    }

    public func with(lifecycle newLifecycle: MutationLifecycle) -> Mutation {
        var copy = self
        copy.lifecycle = newLifecycle
        return copy
    }

    public func rebased() -> Mutation {
        var copy = self
        copy.rebaseCount += 1
        return copy
    }
}
