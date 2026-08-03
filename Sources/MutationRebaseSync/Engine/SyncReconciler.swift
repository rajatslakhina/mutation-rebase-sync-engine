
/// The orchestrator. Owns the ordering of a sync pass and is the only type
/// allowed to change a mutation's lifecycle.
///
/// ## Guarantees this actor makes, and where they come from
///
/// - **Ordering:** mutations are pushed in authoring order, and the log is the
///   single source of that order. The actor's serial execution is what makes
///   "read pending → push → rewrite log" atomic with respect to concurrent
///   `enqueue` calls; without it, a mutation authored mid-pass could be
///   resolved before it was ever sent.
/// - **Effectively-once application:** delivery is at-least-once (a lost ack is
///   retried), and every mutation carries a stable idempotency key, so the
///   server can answer a redelivery with `duplicates` instead of applying it
///   twice. Exactly-once *delivery* is not claimed, because it is not
///   achievable over an unreliable channel — effectively-once *application* is,
///   and it is the property that actually matters.
/// - **No lost writes on failure:** a push that throws leaves its mutations in
///   `.syncing`; the next pass re-sends them under the same keys. The failure
///   mode is a duplicate request, never a dropped user edit.
/// - **Bounded queue growth:** the log enforces a pending ceiling and
///   coalescing runs before every push, so an extended outage degrades into a
///   surfaced error rather than unbounded disk growth.
public actor SyncReconciler {

    private let log: MutationLogStore
    private let transport: SyncTransport
    private let configuration: SyncConfiguration
    /// Monotonic authoring counter. Owned here so the log's order is a
    /// property of this actor's serial execution rather than of a wall clock.
    private var clock: LogicalTime = .zero

    /// Last confirmed canonical state. The UI never renders this directly.
    private var confirmed: DocumentState

    public init(
        log: MutationLogStore,
        transport: SyncTransport,
        configuration: SyncConfiguration = .default
    ) {
        self.log = log
        self.transport = transport
        self.configuration = configuration
        self.confirmed = DocumentState()
    }

    // MARK: - Reads

    /// Server-confirmed state, with no optimistic work applied.
    public func confirmedState() -> DocumentState { confirmed }

    /// What the UI renders: confirmed state with every unconfirmed local intent
    /// replayed on top. Derived on every read rather than stored, so it can
    /// never drift from the log that produces it.
    public func projectedState() async -> DocumentState {
        Materializer.materialize(base: confirmed, replaying: await log.pending())
    }

    public func pendingMutations() async -> [Mutation] { await log.pending() }
    public func auditTrail() async -> [Mutation] { await log.all() }

    // MARK: - Writes

    /// Records a user intent. Returns its idempotency key.
    @discardableResult
    public func enqueue(_ kind: MutationKind) async throws -> MutationID {
        clock = clock.next()
        let mutation = Mutation(
            kind: kind,
            authoredAt: clock,
            baseCursor: confirmed.cursor
        )
        try await log.append(mutation)
        return mutation.id
    }

    // MARK: - The sync pass

    public func sync() async -> SyncPassReport {
        var report = SyncPassReport()
        report.cursor = confirmed.cursor

        // 1. Backpressure first. Shrinking the queue before the network sees it
        //    is strictly cheaper than shrinking it afterwards.
        let coalesceResult = LogCompactor.coalesce(await log.all())
        if coalesceResult.didCompact {
            await log.replaceAll(with: coalesceResult.kept)
            report.coalesced = coalesceResult.dropped
        }

        // 2. Push a bounded batch under stable idempotency keys.
        let pending = await log.pending()
        let batch = Array(pending.prefix(configuration.pushBatchSize))
        if !batch.isEmpty {
            await markLifecycle(.syncing, for: batch.map(\.id))
            report.pushed = batch.map(\.id)
            do {
                let ack = try await transport.push(batch)
                report.accepted = ack.accepted
                report.duplicates = ack.duplicates
                report.rejected = ack.rejected
                // A duplicate is an acceptance the client simply asked for
                // twice. Treating it any other way would strand the mutation.
                await markLifecycle(.resolved, for: ack.accepted + ack.duplicates)
                for rejection in ack.rejected {
                    await markLifecycle(.quarantined(rejection.reason), for: [rejection.id])
                }
            } catch {
                // Leave the batch in `.syncing` — see the type's doc comment.
                // The next pass re-sends it under the same keys.
                report.failure = describe(error)
                await markLifecycle(.queued, for: batch.map(\.id))
                return report
            }
        }

        // 3. Pull canonical state.
        do {
            switch try await transport.pull(since: confirmed.cursor) {
            case let .delta(changes, cursor):
                report.pulledChangeCount = changes.count
                apply(changes)
                confirmed.advance(to: cursor)
            case let .fullResync(snapshot, cursor):
                report.didFullResync = true
                confirmed = snapshot
                confirmed.advance(to: cursor)
            }
            report.cursor = confirmed.cursor
        } catch {
            report.failure = describe(error)
            return report
        }

        // 4. Rebase whatever is still unconfirmed onto the new base.
        let survivorsInput = await log.pending()
        let rebase = Rebaser.rebase(
            pending: survivorsInput,
            onto: confirmed,
            rebaseBudget: configuration.rebaseBudget
        )
        report.rebase = rebase.report
        await commitRebase(rebase, from: survivorsInput)

        // 5. Prune resolved history.
        if configuration.compactsResolvedEntries {
            report.compactedEntries = await log.compactResolved(upTo: confirmed.cursor)
        }
        return report
    }

    // MARK: - Internals

    private func apply(_ changes: [RemoteChange]) {
        for change in changes {
            switch change {
            case let .upsert(item):
                if confirmed.isTombstoned(item.id) { continue }
                confirmed.insert(item)
            case let .delete(id):
                confirmed.remove(id: id)
            }
        }
    }

    private func markLifecycle(_ lifecycle: MutationLifecycle, for ids: [MutationID]) async {
        guard !ids.isEmpty else { return }
        let target = Set(ids)
        let updated = await log.all().map { entry -> Mutation in
            target.contains(entry.id) ? entry.with(lifecycle: lifecycle) : entry
        }
        await log.replaceAll(with: updated)
    }

    private func commitRebase(_ result: RebaseResult, from input: [Mutation]) async {
        let survivorsByID = Dictionary(
            result.survivors.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let quarantineByID = Dictionary(
            result.report.quarantined.map { ($0.id, $0.reason) },
            uniquingKeysWith: { first, _ in first }
        )
        let satisfied = Set(result.report.alreadySatisfied)
        let touched = Set(input.map(\.id))

        let updated = await log.all().map { entry -> Mutation in
            guard touched.contains(entry.id) else { return entry }
            if let reason = quarantineByID[entry.id] {
                return entry.with(lifecycle: .quarantined(reason))
            }
            if let survivor = survivorsByID[entry.id] {
                return survivor
            }
            if satisfied.contains(entry.id) {
                return entry.with(lifecycle: .resolved)
            }
            return entry
        }
        await log.replaceAll(with: updated)
    }

    private func describe(_ error: Error) -> String {
        if let syncError = error as? SyncError {
            switch syncError {
            case let .transportFailed(reason): return reason
            case let .logAtCapacity(pending, capacity): return "log full (\(pending)/\(capacity))"
            }
        }
        return String(describing: error)
    }
}
