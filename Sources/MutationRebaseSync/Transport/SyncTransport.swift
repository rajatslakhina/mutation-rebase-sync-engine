
/// One entry from the server's canonical change log.
public enum RemoteChange: Sendable, Equatable, Codable {
    case upsert(Item)
    case delete(ItemID)

    public var targetID: ItemID {
        switch self {
        case let .upsert(item): return item.id
        case let .delete(id): return id
        }
    }
}

/// A mutation the server refused.
///
/// The reason is the same typed enum the client's own rebaser produces, not a
/// string. That matters: "the row was deleted before your write landed" is a
/// state the client can reason about and explain to a user, and it should not
/// degrade into an opaque message just because it crossed the network. Free-form
/// server text is still representable, via `.rejectedByServer`.
public struct RejectedMutation: Sendable, Equatable, Codable {
    public let id: MutationID
    public let reason: QuarantineReason

    public init(id: MutationID, reason: QuarantineReason) {
        self.id = id
        self.reason = reason
    }
}

/// The server's response to a push.
///
/// `duplicates` is the whole reason this design survives an unreliable network:
/// a redelivered mutation is answered with "I already have that key", which the
/// client treats exactly like an acceptance. At-least-once delivery plus
/// idempotency keys equals effectively-once application.
public struct PushAck: Sendable, Equatable {
    public let accepted: [MutationID]
    public let duplicates: [MutationID]
    public let rejected: [RejectedMutation]
    public let cursor: SyncCursor

    public init(
        accepted: [MutationID] = [],
        duplicates: [MutationID] = [],
        rejected: [RejectedMutation] = [],
        cursor: SyncCursor
    ) {
        self.accepted = accepted
        self.duplicates = duplicates
        self.rejected = rejected
        self.cursor = cursor
    }
}

/// The server's response to a pull.
public enum PullResponse: Sendable, Equatable {
    /// Incremental changes since the requested cursor.
    case delta(changes: [RemoteChange], cursor: SyncCursor)
    /// The requested cursor has been compacted away on the server, so no delta
    /// can be constructed and the client must reset to a snapshot. Every
    /// cursor-based protocol needs this escape hatch; the ones that omit it
    /// strand long-offline clients permanently.
    case fullResync(snapshot: DocumentState, cursor: SyncCursor)
}

/// The network seam. Deliberately narrow: two calls, both idempotent-safe.
public protocol SyncTransport: Sendable {
    func push(_ mutations: [Mutation]) async throws -> PushAck
    func pull(since cursor: SyncCursor) async throws -> PullResponse
}
