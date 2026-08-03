
/// A mutation that did not survive a rebase, and why.
public struct QuarantineRecord: Sendable, Equatable, Codable {
    public let id: MutationID
    public let reason: QuarantineReason

    public init(id: MutationID, reason: QuarantineReason) {
        self.id = id
        self.reason = reason
    }
}

/// What one rebase pass did. Surfaced to the UI and to tests, because "the sync
/// worked" is not an observable claim — "3 replayed, 1 quarantined because its
/// target was deleted remotely" is.
public struct RebaseReport: Sendable, Equatable {
    public let ontoCursor: SyncCursor
    public let replayed: [MutationID]
    public let alreadySatisfied: [MutationID]
    public let quarantined: [QuarantineRecord]

    public init(
        ontoCursor: SyncCursor,
        replayed: [MutationID] = [],
        alreadySatisfied: [MutationID] = [],
        quarantined: [QuarantineRecord] = []
    ) {
        self.ontoCursor = ontoCursor
        self.replayed = replayed
        self.alreadySatisfied = alreadySatisfied
        self.quarantined = quarantined
    }

    public var isNoop: Bool {
        replayed.isEmpty && alreadySatisfied.isEmpty && quarantined.isEmpty
    }
}

public struct RebaseResult: Sendable, Equatable {
    /// Base state with the surviving pending work replayed on top — what the UI
    /// should render.
    public let projectedState: DocumentState
    /// The pending entries that are still worth sending, with their rebase
    /// counters advanced.
    public let survivors: [Mutation]
    public let report: RebaseReport
}

/// Replays unconfirmed local intents on top of newly-pulled canonical state.
///
/// This is git rebase for application state: the server's log is the trunk, the
/// client's unconfirmed mutations are the local commits, and every pull replays
/// those commits onto the new tip. Commits that no longer apply are dropped with
/// a stated reason rather than silently discarded or force-pushed over the
/// server's version.
public enum Rebaser {

    /// - Parameters:
    ///   - pending: unconfirmed mutations, in authoring order.
    ///   - base: freshly-pulled canonical state.
    ///   - rebaseBudget: how many times a single mutation may be replayed before
    ///     it is treated as a poison pill. A mutation that keeps surviving
    ///     rebases without ever being accepted is, empirically, one that never
    ///     will be — and it holds up everything queued behind it.
    public static func rebase(
        pending: [Mutation],
        onto base: DocumentState,
        rebaseBudget: Int = 8
    ) -> RebaseResult {
        // A non-positive budget would quarantine every mutation on first contact,
        // which is never what a caller means. Clamp instead of trapping.
        let budget = max(1, rebaseBudget)

        var state = base
        var survivors: [Mutation] = []
        var replayed: [MutationID] = []
        var satisfied: [MutationID] = []
        var quarantined: [QuarantineRecord] = []

        for mutation in pending {
            // Work already in flight is replayed to keep the projection honest,
            // but is never quarantined here: the server may have accepted it and
            // the ack simply has not come back yet. Only the push path may
            // retire an in-flight entry.
            let isInFlight = mutation.lifecycle == .syncing

            if !isInFlight, mutation.rebaseCount >= budget {
                quarantined.append(QuarantineRecord(id: mutation.id, reason: .rebaseBudgetExhausted))
                continue
            }

            switch Materializer.apply(mutation.kind, to: state) {
            case let .applied(next):
                state = next
                replayed.append(mutation.id)
                survivors.append(mutation.rebased())

            case .alreadySatisfied:
                // The server already reflects this intent. Keeping it queued
                // would push a redundant write; dropping it is safe precisely
                // because the observable outcome is identical.
                satisfied.append(mutation.id)
                if isInFlight {
                    survivors.append(mutation)
                }

            case let .impossible(reason):
                if isInFlight {
                    survivors.append(mutation)
                } else {
                    quarantined.append(QuarantineRecord(id: mutation.id, reason: reason))
                }
            }
        }

        return RebaseResult(
            projectedState: state,
            survivors: survivors,
            report: RebaseReport(
                ontoCursor: base.cursor,
                replayed: replayed,
                alreadySatisfied: satisfied,
                quarantined: quarantined
            )
        )
    }
}
