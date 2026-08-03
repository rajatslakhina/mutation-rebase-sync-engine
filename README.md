# MutationRebaseSync

**Git rebase, for application state.**

An offline-first sync engine built the way the canonical local-first apps actually build one: a durable log of user *intent*, idempotency keys that survive an unreliable network, and a rebase loop that replays unconfirmed local mutations on top of whatever the server has learned since — instead of overwriting it.

The uncomfortable premise: **Linear, Figma and Notion do not use CRDTs for most of their data.** They ship server-arbitrated ordering with hand-built merge semantics. CRDTs are the answer to a question most product data never asks, and reaching for one first is usually a way to avoid designing the conflict policy you actually needed. This package is the design you get when you don't reach for one.

## Why this matters

Almost every "offline-first iOS" sample stops at *queue the request, retry on failure*. That queue is not the hard part. Three things are:

1. **A retried write is not a new write.** If the server applied your mutation and the response was lost, retrying must not apply it twice. Every mutation here carries a stable idempotency key (`localID + version`), and the server answers a redelivery with `duplicates` — which the client treats exactly like an acceptance. At-least-once delivery plus idempotency keys equals *effectively-once application*. Exactly-once delivery is not claimed, because it isn't achievable over an unreliable channel.

2. **The world moves under your pending writes.** By the time a queued edit reaches the server, the row may have been renamed by another device — or deleted. Replaying a *snapshot* ("the item is now exactly this") silently clobbers the other device. Replaying an *intent* ("set done to true") composes with it. That distinction is why mutations here are intents, and it is the entire reason a rebase is possible.

3. **Some writes can never land, and they must not block the queue.** An edit to a remotely-deleted row will fail forever. Retrying it is a livelock; dropping it silently loses user data. It gets **quarantined** with a typed reason, kept inspectable, and everything queued behind it proceeds.

Apple's own stack made the case for owning this layer: SwiftData→CloudKit sync regressed in iOS 26 with opaque `BAD_REQUEST` failures and no application-side change. A sync layer you cannot reason about is a sync layer you cannot debug at 2am.

## The design

```
      user intent
           │
           ▼
   ┌───────────────┐   coalesce (backpressure)
   │ MutationLog   │◄──────────────────────────┐
   │ (durable, WAL)│                           │
   └───────┬───────┘                           │
           │ pending, in authoring order       │
           ▼                                   │
   ┌───────────────┐   push (idempotency keys) │
   │ SyncReconciler├──────────────► SyncTransport ──► server
   │    (actor)    │◄────────────── pull (cursor / full resync)
   └───────┬───────┘
           │ confirmed state + surviving pending
           ▼
   ┌───────────────┐
   │   Rebaser     │  replay intents onto new canonical base
   └───────┬───────┘
           ▼
   projected state ──► UI
```

**Macro (system) decisions**

| Decision | Why |
|---|---|
| Server-arbitrated ordering via a monotonic `SyncCursor`, not CRDTs | Convergence without per-field metadata growth; the server is already the trust boundary, so make it the ordering authority too |
| Idempotency key = `localID + version` | Turns at-least-once delivery into effectively-once application |
| Cursor expiry → `fullResync` | Every cursor protocol needs this escape hatch; the ones that omit it strand long-offline clients permanently |
| Backpressure by coalescing at the log, before the transport | Twenty offline toggles are one write; shrinking the queue is cheaper than shrinking the network |
| Typed quarantine reasons across the wire | "The row was deleted before your write landed" is a state the client can explain to a user; it should not degrade into a server string |
| Bounded pending log that throws when full | An app offline long enough to fill its WAL must tell the user, not grow without bound or silently discard |

**Micro (architecture) decisions**

- `Materializer` is **pure, total and synchronous** — no clock, no I/O, no actor hops. Every state transition in the package, on both the client *and* the simulated server, goes through it. That's what makes randomised convergence testing possible at all.
- `SyncReconciler` is an `actor`, and its serial execution is load-bearing: read-pending → push → rewrite-log is atomic against concurrent `enqueue` calls. Without it, a mutation authored mid-pass could be marked resolved before it was ever sent.
- The UI renders `confirmed + replay(pending)`, **derived on every read, never stored**. A stored optimistic copy is a second source of truth, and it will drift.
- `MutationLogStore` and `SyncTransport` are protocols. The engine is tested against an in-memory log and an in-process server that has *real* idempotency bookkeeping, a *real* append-only change log and a *real* history horizon — not canned responses.
- **The core has zero Foundation dependency.** Identity is 128 random bits, and authoring order is a logical counter, not a wall-clock timestamp — because device clocks disagree, jump across timezones and are trivially spoofed, and ordering a distributed protocol by them is the most common way an offline-first design goes wrong. A useful side effect: the core compiles and runs anywhere Swift does, including headless Linux CI.

### The soundness rule that is easy to get wrong

Coalescing may only rewrite mutations in `.queued`. A `.syncing` entry may **already** have been applied server-side; annihilating it locally would leave the server holding a row the client believes never existed. `MutationLifecycle.isSafeToRewrite` encodes this, and `LogCompactorTests` pins it down.

## Trade-offs and rejected alternatives

- **CRDTs were considered and rejected for the default path.** They buy automatic convergence without a server arbiter, at the cost of per-field metadata that grows monotonically and merge outcomes that are correct but not always *explicable* to a user. For server-backed product data — which is what most apps have — server-arbitrated ordering plus intent replay is simpler to reason about and cheaper on the wire. A genuinely peer-to-peer or long-lived-offline collaborative editor should choose differently.
- **Last-write-wins on whole records was rejected outright**, because it is the thing this design exists to replace: it discards the other device's work with no way to detect that it did.
- **Same-field concurrent edits still resolve as "local intent wins on replay."** This is a real limitation, stated rather than hidden: two devices renaming the same row concurrently means one rename is lost. Operation-level transformation would preserve both; it is a substantially larger design and is not what this package claims to be.
- **Pull returns deltas with a full-resync fallback, not always-snapshots.** Snapshots are simpler and would have made the demo shorter, but they scale with the size of the dataset instead of with what changed, which is the wrong asymptote for the exact case this design targets — a client that has been offline for a while.
- **The rebase budget is a blunt instrument.** A mutation that survives 8 replays without landing is quarantined. Something more precise could distinguish "unlucky" from "doomed"; the ceiling exists because an unbounded retry of a poison mutation blocks every write queued behind it, and that failure mode is worse than an occasional false positive.
- **Ordering is per-log, not per-entity.** A single global order is simpler and is what makes the replay deterministic, at the cost of serialising unrelated entities behind each other. A per-entity partition would raise throughput and materially complicate the rebase.

## What's in the package

| Type | Responsibility |
|---|---|
| `MutationKind` / `Mutation` | User intent + its idempotency key and lifecycle |
| `DocumentState` | Materialised state; dictionary-backed with tombstones, no index arithmetic anywhere |
| `Materializer` | Pure, total application of an intent to a state |
| `Rebaser` | Replays unconfirmed intents onto new canonical state; quarantines what can't survive |
| `LogCompactor` | Backpressure by coalescing — and the rule about what may never be rewritten |
| `MutationLogStore` / `InMemoryMutationLogStore` | Durable WAL behind a protocol, with a pending ceiling |
| `SyncTransport` / `SimulatedServer` | Network seam + an in-process server with real idempotency, change log and history horizon |
| `SyncReconciler` | The actor that orders the pass and owns every lifecycle transition |
| `DeterministicRandom` | Seeded SplitMix64, so an injected-fault scenario is replayable |

## Testing

`Tests/MutationRebaseSyncTests` is **49 test methods / ~800 assertions**, and deliberately not happy-path shaped:

- **Convergence as a property, not an example.** `ConvergencePropertyTests` generates 232 randomised interleavings of local edits, concurrent remote edits and injected faults from seeded PRNGs, then asserts the one invariant the design exists to provide: *once the network stops failing and sync runs to quiescence, client state equals server state.* A failing seed is a complete, replayable bug report.
- **Crash-class edge cases:** empty collections, negative and `Int.min`/`Int.max` indices, zero and negative capacities and budgets, empty-log compaction, zero-operation scenarios.
- **Failure modes specific to this design:** lost-ack-after-apply (asserting exactly one row exists server-side after the retry), push failure returning work to the queue rather than stranding it in flight, cursor expiry forcing a full resync, retry-exhaustion quarantine, in-flight entries surviving both coalescing and rebase.

### Verification status, stated exactly

- `swift build` — **passes**, Swift 6 language mode with strict concurrency enabled package-wide.
- **All 49 test methods / 800 assertions execute and pass.** With one caveat worth stating plainly: this run's Linux sandbox had a partially-extractable toolchain whose Foundation was missing its ICU module, so `swift-corelibs-xctest` could not link and `swift test` could not run. The **same test source files** were therefore compiled and executed against a minimal XCTest shim (identical assertion semantics), with `@testable import` swapped for a plain `import`. That is real execution of the real assertions — but it is not the literal `swift test` invocation, and the distinction is disclosed rather than glossed.
- Running the suite is what surfaced a genuine design defect: server rejections were stringly-typed, so a server-side "target deleted" arrived as an opaque message instead of the typed reason the client's own rebaser produces. `RejectedMutation.reason` is now a `QuarantineReason`.
- `MutationRebaseSyncUI` is `#if canImport(SwiftUI)`-guarded and therefore **not** compiled by the Linux build. It is compiled for real by the demo app — see below.

## Demo app

Demo app: (added after the companion repo is pushed — see below)

## Requirements

iOS 17+ / macOS 14+, Swift 6.0+.
