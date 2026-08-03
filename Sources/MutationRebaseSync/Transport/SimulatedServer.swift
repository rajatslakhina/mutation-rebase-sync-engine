
/// How unreliable the simulated server is. All faults are drawn from a seeded
/// PRNG, so a scenario that fails is a scenario that can be replayed.
public struct FaultProfile: Sendable, Equatable {
    /// Probability that a push is lost *after* the server applied it — the
    /// nastiest real-world failure, because the client must retry work the
    /// server already has.
    public var lostAckRate: Double
    /// Probability that a push fails before reaching the server.
    public var pushFailureRate: Double
    /// Probability that a pull fails.
    public var pullFailureRate: Double
    /// Probability that the server rejects an otherwise valid mutation.
    public var rejectionRate: Double

    public init(
        lostAckRate: Double = 0,
        pushFailureRate: Double = 0,
        pullFailureRate: Double = 0,
        rejectionRate: Double = 0
    ) {
        self.lostAckRate = lostAckRate
        self.pushFailureRate = pushFailureRate
        self.pullFailureRate = pullFailureRate
        self.rejectionRate = rejectionRate
    }

    public static let reliable = FaultProfile()
    public static let flaky = FaultProfile(
        lostAckRate: 0.25,
        pushFailureRate: 0.20,
        pullFailureRate: 0.15,
        rejectionRate: 0.0
    )
}

/// An in-process stand-in for the canonical server.
///
/// It is not a mock that returns canned answers — it maintains a real
/// append-only change log, real idempotency-key bookkeeping and a real history
/// horizon, because the client behaviours worth testing (redelivery, cursor
/// expiry, concurrent remote edits) only appear against a server that actually
/// has those properties.
public actor SimulatedServer: SyncTransport {

    private var state = DocumentState()
    private var changeLog: [(cursor: SyncCursor, change: RemoteChange)] = []
    /// What the server decided for every idempotency key it has ever seen.
    ///
    /// Storing the *outcome*, not just the key, is what makes redelivery
    /// genuinely idempotent. A table that remembers only "I've seen this" turns
    /// a rejection into an acceptance the moment an acknowledgement is lost:
    /// the retry matches the key, gets answered "duplicate", and the client
    /// records a write the server actually refused. In production this table is
    /// bounded and TTL'd; here it is exact so tests can assert on it.
    private var appliedKeys: [MutationID: RecordedOutcome] = [:]

    private enum RecordedOutcome: Sendable, Equatable {
        case accepted
        case rejected(QuarantineReason)
    }
    private var nextCursorValue = 1
    /// Changes at or below this cursor have been compacted away, forcing any
    /// client that far behind into a full resync.
    private var historyHorizon = SyncCursor.origin
    private var rng: DeterministicRandom
    private var faults: FaultProfile

    public init(seed: UInt64 = 0, faults: FaultProfile = .reliable) {
        self.rng = DeterministicRandom(seed: seed)
        self.faults = faults
    }

    // MARK: - Inspection (tests and demo UI)

    public var canonicalState: DocumentState { state }
    public var appliedKeyCount: Int { appliedKeys.count }
    public var currentCursor: SyncCursor { SyncCursor(nextCursorValue - 1) }

    public func setFaults(_ newFaults: FaultProfile) { faults = newFaults }

    /// Simulates a second device (or a backend job) editing canonical state.
    public func applyRemoteChange(_ kind: MutationKind) {
        record(kind)
    }

    /// Simulates log compaction: the server discards history below `cursor`, so
    /// clients behind it can no longer be served a delta.
    public func compactHistory(below cursor: SyncCursor) {
        historyHorizon = max(historyHorizon, cursor)
        changeLog.removeAll { $0.cursor <= cursor }
    }

    // MARK: - SyncTransport

    public func push(_ mutations: [Mutation]) async throws -> PushAck {
        if rng.chance(faults.pushFailureRate) {
            throw SyncError.transportFailed("push dropped in flight")
        }

        var accepted: [MutationID] = []
        var duplicates: [MutationID] = []
        var rejected: [RejectedMutation] = []

        for mutation in mutations {
            if let recorded = appliedKeys[mutation.id] {
                // The defining behaviour of this design: a redelivery is
                // answered from the recorded outcome, not re-evaluated.
                switch recorded {
                case .accepted:
                    duplicates.append(mutation.id)
                case let .rejected(reason):
                    rejected.append(RejectedMutation(id: mutation.id, reason: reason))
                }
                continue
            }
            if rng.chance(faults.rejectionRate) {
                let reason = QuarantineReason.rejectedByServer("validation failed")
                appliedKeys[mutation.id] = .rejected(reason)
                rejected.append(RejectedMutation(id: mutation.id, reason: reason))
                continue
            }
            switch Materializer.apply(mutation.kind, to: state) {
            case .applied:
                record(mutation.kind)
                appliedKeys[mutation.id] = .accepted
                accepted.append(mutation.id)
            case .alreadySatisfied:
                appliedKeys[mutation.id] = .accepted
                accepted.append(mutation.id)
            case let .impossible(reason):
                appliedKeys[mutation.id] = .rejected(reason)
                rejected.append(RejectedMutation(id: mutation.id, reason: reason))
            }
        }

        if rng.chance(faults.lostAckRate) {
            // Applied, then the response vanished. The client will retry with
            // the same keys and get `duplicates` back on the next pass.
            throw SyncError.transportFailed("ack lost after apply")
        }

        return PushAck(accepted: accepted, duplicates: duplicates, rejected: rejected)
    }

    public func pull(since cursor: SyncCursor) async throws -> PullResponse {
        if rng.chance(faults.pullFailureRate) {
            throw SyncError.transportFailed("pull failed")
        }
        if cursor < historyHorizon {
            return .fullResync(snapshot: state, cursor: currentCursor)
        }
        let changes = changeLog.filter { $0.cursor > cursor }.map(\.change)
        return .delta(changes: changes, cursor: currentCursor)
    }

    // MARK: - Internals

    private func record(_ kind: MutationKind) {
        guard case let .applied(next) = Materializer.apply(kind, to: state) else { return }

        // Decide the change first, and only then consume a cursor. Consuming it
        // earlier would leave a permanent hole in the change log at a cursor
        // value clients have already advanced past.
        let change: RemoteChange
        switch kind {
        case let .delete(id):
            change = .delete(id)
        default:
            guard let item = next.item(id: kind.targetID) else { return }
            change = .upsert(item)
        }

        state = next
        let cursor = SyncCursor(nextCursorValue)
        nextCursorValue += 1
        state.advance(to: cursor)
        changeLog.append((cursor: cursor, change: change))
    }
}
