
public struct SyncConfiguration: Sendable, Equatable {
    /// Maximum mutations sent in a single push. Bounds request size and limits
    /// how much work a single lost ack puts back in doubt.
    public var pushBatchSize: Int
    /// How many times a mutation may be replayed onto a newer base before it is
    /// treated as a poison pill.
    public var rebaseBudget: Int
    /// Whether resolved log entries are pruned after a successful pass.
    public var compactsResolvedEntries: Bool

    public init(
        pushBatchSize: Int = 25,
        rebaseBudget: Int = 8,
        compactsResolvedEntries: Bool = true
    ) {
        // Clamped, not asserted: a caller passing 0 should get sane behaviour,
        // not a crash in a background sync task.
        self.pushBatchSize = max(1, pushBatchSize)
        self.rebaseBudget = max(1, rebaseBudget)
        self.compactsResolvedEntries = compactsResolvedEntries
    }

    public static let `default` = SyncConfiguration()
}

/// Everything one sync pass did, in the order it did it.
public struct SyncPassReport: Sendable, Equatable {
    public var coalesced: [MutationID] = []
    public var pushed: [MutationID] = []
    public var accepted: [MutationID] = []
    public var duplicates: [MutationID] = []
    public var rejected: [RejectedMutation] = []
    public var pulledChangeCount: Int = 0
    public var didFullResync: Bool = false
    public var rebase: RebaseReport?
    public var compactedEntries: Int = 0
    public var failure: String?
    public var cursor: SyncCursor = .origin

    public init() {}

    public var succeeded: Bool { failure == nil }

    /// One-line form for the demo's activity feed.
    public var summary: String {
        if let failure { return "failed — \(failure)" }
        var parts: [String] = []
        if !pushed.isEmpty { parts.append("pushed \(pushed.count)") }
        if !accepted.isEmpty { parts.append("accepted \(accepted.count)") }
        if !duplicates.isEmpty { parts.append("dedup \(duplicates.count)") }
        if !rejected.isEmpty { parts.append("rejected \(rejected.count)") }
        if !coalesced.isEmpty { parts.append("coalesced \(coalesced.count)") }
        if didFullResync { parts.append("full resync") }
        if pulledChangeCount > 0 { parts.append("pulled \(pulledChangeCount)") }
        if let rebase, !rebase.replayed.isEmpty { parts.append("replayed \(rebase.replayed.count)") }
        if let rebase, !rebase.quarantined.isEmpty { parts.append("quarantined \(rebase.quarantined.count)") }
        if parts.isEmpty { parts.append("nothing to do") }
        return parts.joined(separator: " · ") + " \(cursor)"
    }
}
