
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
/// A push acknowledgement carries outcomes only — deliberately **not** the
/// server's cursor.
///
/// Returning a cursor here is the obvious-looking design and it is a trap: the
/// client has not applied the changes that cursor covers, so adopting it makes
/// the following `pull(since:)` skip them permanently. Cursor advancement is the
/// exclusive job of `pull`, which hands over the changes and the position that
/// describes them together. (This was found the hard way — adopting the ack's
/// cursor broke 183 of the 233 randomised convergence scenarios.)
public struct PushAck: Sendable, Equatable {
    public let accepted: [MutationID]
    public let duplicates: [MutationID]
    public let rejected: [RejectedMutation]

    public init(
        accepted: [MutationID] = [],
        duplicates: [MutationID] = [],
        rejected: [RejectedMutation] = []
    ) {
        self.accepted = accepted
        self.duplicates = duplicates
        self.rejected = rejected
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
