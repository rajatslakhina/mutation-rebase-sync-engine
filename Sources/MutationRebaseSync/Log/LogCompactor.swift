
public struct CoalesceResult: Sendable, Equatable {
    public let kept: [Mutation]
    public let dropped: [MutationID]

    public var didCompact: Bool { !dropped.isEmpty }
}

/// Backpressure applied at the log, not at the network.
///
/// A user toggling a switch twenty times while offline should produce one write,
/// not twenty. Coalescing is the cheapest possible form of backpressure — it
/// shrinks the queue before it ever reaches the transport.
///
/// **The soundness rule, and it is not negotiable:** only entries in `.queued`
/// may be rewritten or dropped. A `.syncing` entry may already have been applied
/// server-side; removing it locally would make the client believe work happened
/// that it can no longer prove, and removing a `create` whose ack is in flight
/// would orphan every later mutation targeting that item.
public enum LogCompactor {

    public static func coalesce(_ log: [Mutation]) -> CoalesceResult {
        guard log.count > 1 else {
            return CoalesceResult(kept: log, dropped: [])
        }

        var dropped: Set<MutationID> = []

        // Pass 1 — a queued delete annihilates the queued create of the same
        // item plus every queued edit in between. That work never reached the
        // server, so from the server's point of view it never happened.
        for (index, mutation) in log.enumerated() {
            guard case let .delete(deletedID) = mutation.kind,
                  mutation.lifecycle.isSafeToRewrite else { continue }

            var sawUntransmittedCreate = false
            // Bounded by `index`, so this slice is always in range.
            for earlier in log[log.startIndex..<index] where earlier.kind.targetID == deletedID {
                guard earlier.lifecycle.isSafeToRewrite else {
                    // Something for this item is already in flight — the server
                    // may know about the item, so the delete must genuinely be
                    // sent and nothing may be annihilated.
                    sawUntransmittedCreate = false
                    break
                }
                if case .create = earlier.kind { sawUntransmittedCreate = true }
            }

            guard sawUntransmittedCreate else { continue }
            for earlier in log[log.startIndex..<index] where earlier.kind.targetID == deletedID {
                dropped.insert(earlier.id)
            }
            dropped.insert(mutation.id)
        }

        // Pass 2 — a queued write superseded by a later queued write of the same
        // shape on the same item is unobservable and can be dropped.
        for (index, mutation) in log.enumerated() {
            guard mutation.lifecycle.isSafeToRewrite, !dropped.contains(mutation.id) else { continue }
            let laterStart = log.index(after: index)
            guard laterStart < log.endIndex else { continue }
            for later in log[laterStart..<log.endIndex] {
                guard later.lifecycle.isSafeToRewrite, !dropped.contains(later.id) else { continue }
                if later.kind.supersedes(mutation.kind) {
                    dropped.insert(mutation.id)
                    break
                }
                // A delete of the same target ends the search: anything before it
                // was handled by pass 1 or must be preserved.
                if case .delete = later.kind, later.kind.targetID == mutation.kind.targetID { break }
            }
        }

        let kept = log.filter { !dropped.contains($0.id) }
        return CoalesceResult(kept: kept, dropped: log.compactMap { dropped.contains($0.id) ? $0.id : nil })
    }
}
