# MutationRebaseSync

[![CI](https://github.com/rajatslakhina/mutation-rebase-sync-engine/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/mutation-rebase-sync-engine/actions/workflows/ci.yml)

**Git rebase, for application state.**

An offline-first sync engine built the way the canonical local-first apps actually build one: a durable log of user *intent*, idempotency keys that survive an unreliable network, and a rebase loop that replays unconfirmed local mutations on top of whatever the server has learned since — instead of overwriting it.

The uncomfortable premise: **most local-first products you would name as CRDT poster children are not CRDT-shaped where it counts.** Linear and Notion ship server-arbitrated ordering with hand-built merge semantics. (Figma is the honest counter-example and worth stating precisely: its multiplayer engine is CRDT-*inspired*, using per-property last-write-wins registers — a CRDT primitive — rather than a general CRDT document, and it still leans on a central server for ordering.) The pattern underneath all three is the same: *someone arbitrates, and the client replays its intent on top.* ([Linear's sync engine](https://linear.app/blog/scaling-the-linear-sync-engine), [Figma's multiplayer writeup](https://www.figma.com/blog/how-figmas-multiplayer-technology-works/), [Notion's data model](https://www.notion.com/blog/data-model-behind-notion)) CRDTs answer a question most product data never asks, and reaching for one first is often a way to avoid designing the conflict policy you actually needed. This package is the design you get when you don't reach for one.

## Why this matters

Almost every "offline-first iOS" sample stops at *queue the request, retry on failure*. That queue is not the hard part. Three things are:

1. **A retried write is not a new write.** If the server applied your mutation and the response was lost, retrying must not apply it twice. Every mutation here carries a stable idempotency key (`localID + version`), and the server answers a redelivery with `duplicates` — which the client treats exactly like an acceptance. At-least-once delivery plus idempotency keys equals *effectively-once application*. Exactly-once delivery is not claimed, because it isn't achievable over an unreliable channel.

2. **The world moves under your pending writes.** By the time a queued edit reaches the server, the row may have been renamed by another device — or deleted. Replaying a *snapshot* ("the item is now exactly this") silently clobbers the other device. Replaying an *intent* ("set done to true") composes with it. That distinction is why mutations here are intents, and it is the entire reason a rebase is possible.

3. **Some writes can never land, and they must not block the queue.** An edit to a remotely-deleted row will fail forever. Retrying it is a livelock; dropping it silently loses user data. It gets **quarantined** with a typed reason, kept inspectable, and everything queued behind it proceeds.

Apple's own stack made the case for owning this layer: teams reported SwiftData→CloudKit sync regressing with opaque `BAD_REQUEST` failures and no application-side change ([Apple Developer Forums](https://developer.apple.com/forums/tags/swiftdata)). A sync layer you cannot reason about is a sync layer you cannot debug at 2am.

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
| An idempotency table stores the **outcome**, not just the key | A table that remembers only "I have seen this" turns a rejection into an acceptance the moment an ack is lost: the retry matches, is answered "duplicate", and the client records a write the server refused |
| Typed quarantine reasons across the wire | "The row was deleted before your write landed" is a state the client can explain to a user; it should not degrade into a server string |
| Bounded pending log that throws when full | An app offline long enough to fill its WAL must tell the user, not grow without bound or silently discard |

**Micro (architecture) decisions**

- `Materializer` is **pure, total and synchronous** — no clock, no I/O, no actor hops. Every state transition in the package, on both the client *and* the simulated server, goes through it. That's what makes randomised convergence testing possible at all.
- `SyncReconciler` is an `actor`, and it is worth being precise about what that does and does not buy — this is the detail an interviewer will probe. Actor isolation makes each individual log read-modify-write run to completion without another task observing a torn state. It does **not** serialise a whole sync pass, because **actors are reentrant across `await`** and a pass suspends three times (log read, push, pull). Two overlapping passes would push the same batch and let one pass's failure handler overwrite a lifecycle the other just learned from the server. An explicit `isSyncing` guard is what prevents that; the actor is not.
- The UI renders `confirmed + replay(pending)`, **derived on every read, never stored**. A stored optimistic copy is a second source of truth, and it will drift.
- `MutationLogStore` and `SyncTransport` are protocols. The engine is tested against an in-memory log and an in-process server that has *real* idempotency bookkeeping, a *real* append-only change log and a *real* history horizon — not canned responses.
- **The core has zero Foundation dependency.** Identity is 128 random bits, and authoring order is a logical counter, not a wall-clock timestamp — because device clocks disagree, jump across timezones and are trivially spoofed, and ordering a distributed protocol by them is the most common way an offline-first design goes wrong. A useful side effect: the core compiles and runs anywhere Swift does, including headless Linux CI.

### The soundness rule that is easy to get wrong

Coalescing may only rewrite a mutation that has **never been transmitted** — `Mutation.isSafeToRewrite`, which is `lifecycle == .queued && !wasTransmitted`.

Keying it off `.queued` alone is the trap, and it is a *silent data-loss* bug rather than a crash. A push whose acknowledgement was lost puts its entries back in `.queued` so they get retried — but the server already applied them. If a later `delete` then annihilated the requeued `create` (both look "queued"), the client would believe the row never existed while the server still holds it; the next pull resurrects the row and the user's delete is gone, with no error anywhere.

`wasTransmitted` is set *before* the request leaves, is monotonic, and is deliberately separate from `lifecycle` for exactly this reason. `LogCompactorTests.testRequeuedAfterFailedPushIsStillNotSafeToRewrite` and `SyncReconcilerTests.testDeleteAfterALostAckIsNotSilentlyAnnihilated` pin it down end to end.

The UI surfaces this state honestly too: such an entry shows as **SENT, UNCONFIRMED** rather than being folded back in with never-sent work.

## Trade-offs and rejected alternatives

- **CRDTs were considered and rejected for the default path.** They buy automatic convergence without a server arbiter, at the cost of per-field metadata that grows monotonically and merge outcomes that are correct but not always *explicable* to a user. For server-backed product data — which is what most apps have — server-arbitrated ordering plus intent replay is simpler to reason about and cheaper on the wire. A genuinely peer-to-peer or long-lived-offline collaborative editor should choose differently.
- **Last-write-wins on whole records was rejected outright**, because it is the thing this design exists to replace: it discards the other device's work with no way to detect that it did.
- **Same-field concurrent edits still resolve as "local intent wins on replay."** This is a real limitation, stated rather than hidden: two devices renaming the same row concurrently means one rename is lost. Operation-level transformation would preserve both; it is a substantially larger design and is not what this package claims to be.
- **Pull returns deltas with a full-resync fallback, not always-snapshots.** Snapshots are simpler and would have made the demo shorter, but they scale with the size of the dataset instead of with what changed, which is the wrong asymptote for the exact case this design targets — a client that has been offline for a while.
- **The rebase budget is a blunt instrument.** A mutation that survives 8 replays without landing is quarantined. Something more precise could distinguish "unlucky" from "doomed"; the ceiling exists because an unbounded retry of a poison mutation blocks every write queued behind it, and that failure mode is worse than an occasional false positive.
- **Tombstones are unbounded here, and that is a real hole rather than an oversight.** `DocumentState.tombstones` only grows. It has to exist — without it a pending `create` replayed after a remote `delete` resurrects the row — but a production deployment needs a garbage-collection horizon, most naturally tied to the server's own history horizon (once no client can be behind cursor N, tombstones below N are unreachable and can be dropped). It is worth naming plainly because this README rejects CRDTs partly for monotonically-growing metadata, and unbounded tombstones are the dual of that same problem.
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
| `Mutation.wasTransmitted` | The flag every rewrite-safety rule hangs off — see below |
| `SyncTransport` / `SimulatedServer` | Network seam + an in-process server with an outcome-recording idempotency table, an append-only change log and a history horizon |
| `SyncReconciler` | The actor that orders the pass and owns every lifecycle transition |
| `DeterministicRandom` | Seeded SplitMix64, so an injected-fault scenario is replayable |

## Testing

`Tests/MutationRebaseSyncTests` is **60 test methods and 139 assertion sites**, which expand to roughly **835 assertion executions** at runtime (the convergence suite loops its three assertions over 233 seeded scenarios). Deliberately not happy-path shaped:

- **Convergence as a property, not an example.** `ConvergencePropertyTests` runs 233 seeded scenarios — 232 randomised interleavings of local edits, concurrent remote edits and injected faults, plus one zero-operation degenerate case, then asserts the one invariant the design exists to provide: *once the network stops failing and sync runs to quiescence, client state equals server state.* A failing seed is a complete, replayable bug report.
- **Crash-class edge cases:** empty collections, negative and `Int.min`/`Int.max` indices, zero and negative capacities and budgets, empty-log compaction, zero-operation scenarios.
- **Failure modes specific to this design:** lost-ack-after-apply (asserting exactly one row exists server-side after the retry), push failure returning work to the queue *while keeping it marked transmitted*, delete-after-lost-ack not being coalesced away, overlapping sync passes being refused rather than interleaved, cursor expiry forcing a full resync, retry-exhaustion quarantine, transmitted entries surviving coalescing and impossibility-rebase but still being subject to the rebase budget.
- **A note on what the convergence property does not cover.** It asserts that client and server agree. It is structurally blind to a class of bug where they agree on the *wrong* state — the lost-ack/coalesce data loss above ends with both sides holding the resurrected row, so convergence is satisfied. That is why the intent-preservation cases are written as explicit end-to-end tests rather than left to the property. A property test is only as good as the property.

### Verification status, stated exactly

- `swift build` — **passes**, Swift 6 language mode with strict concurrency enabled package-wide.
- **`swift test` passes on both Linux and macOS in CI** — all 60 test methods / 139 assertion sites (835 assertion executions at runtime). Worth recording how this got confirmed, because the first pass could not: the machine that authored this package had no usable Swift toolchain, and the one assembled by hand there was missing Foundation's ICU module, so `swift-corelibs-xctest` would not link. The suite was therefore first executed against a minimal XCTest shim with identical assertion semantics — real execution of the real assertions, but not the literal `swift test`. CI has since run the genuine article on both platforms and agreed.
- Running the suite, and then an independent review pass, is what surfaced three genuine defects rather than cosmetic ones: (1) server rejections were stringly-typed, so a server-side "target deleted" arrived as an opaque message instead of the typed reason the client's own rebaser produces — `RejectedMutation.reason` is now a `QuarantineReason`; (2) coalescing keyed off `lifecycle == .queued`, which made the lost-ack data loss described above reachable from the demo UI — hence `wasTransmitted`; (3) the reconciler had no reentrancy guard, so two overlapping `sync()` calls could double-push a batch and one could overwrite the other's server-derived lifecycle — hence `isSyncing`. All three are covered by regression tests.
- **`MutationRebaseSyncUI` is genuinely type-checked, by the macOS CI job.** This needs saying precisely, because the Linux job does *not* do it: the layer is `#if canImport(SwiftUI)`-guarded, so on Linux it compiles to an empty module and a green Linux badge would attest to nothing. The macOS job exists for exactly that reason and compiles it for real (Xcode 26.6 / Swift 6.3.3 at time of writing). It earned its place immediately — the first run failed, because the `macos-14` image ships Xcode 15.4 (Swift 5.10) and cannot even parse a `swift-tools-version: 6.0` manifest; the job now selects the newest installed Xcode rather than pinning a version the image will eventually drop.
- **What is still not verified, and will not be by CI:** the app has never been launched on a Simulator and `Demo.xcodeproj` has never been opened in Xcode. Computer-use approval is not grantable during an unattended scheduled run on this platform, so there are no screenshots either — the demo repo ships without images rather than with mockups, and says so.

## Using it

Add the package:

```swift
.package(url: "https://github.com/rajatslakhina/mutation-rebase-sync-engine.git", branch: "main")
```

Wire a reconciler to your own transport and drive it:

```swift
import MutationRebaseSync

// Your transport talks to your backend; `SimulatedServer` is the in-package
// stand-in used by the tests and the demo.
let engine = SyncReconciler(
    log: InMemoryMutationLogStore(capacity: 500),
    transport: myTransport,
    configuration: SyncConfiguration(pushBatchSize: 25, rebaseBudget: 8)
)

// Capture intent. Returns immediately; nothing blocks on the network.
let item = ItemID()
try await engine.enqueue(.create(id: item, title: "Buy milk"))
try await engine.enqueue(.setDone(id: item, isDone: true))

// Render this, not the confirmed state: it is confirmed + replayed pending.
let visible = await engine.projectedState().orderedItems

// Run a pass whenever you like — on a timer, on connectivity, on foreground.
let report = await engine.sync()
print(report.summary)   // e.g. "pushed 2 · accepted 2 · pulled 1 · replayed 1 @7"
```

To implement `SyncTransport` against a real backend you need two calls: `push([Mutation])`, which must be idempotent on `Mutation.id`, and `pull(since:)`, which returns either a delta or a full resync when the cursor has aged out.

### Building and testing locally

```bash
swift build
swift test
```

The core is Foundation-free, so both work on Linux as well as macOS — CI runs them on both, and the macOS job is the one that actually type-checks the SwiftUI layer.

## Demo app

**[`mutation-rebase-sync-engine-demo-app`](https://github.com/rajatslakhina/mutation-rebase-sync-engine-demo-app)** — a separate `Demo.xcodeproj` that consumes this package through a **remote** `XCRemoteSwiftPackageReference` (branch `main`), exactly the way any external consumer would, rather than by a path on disk. Two views of the same checklist — this device and the server — side by side, with the mutation log that reconciles them. Go offline, edit, let the other device change the same rows, come back online, and watch the rebase happen.

That repo's README states its own verification status, including the fact that a live Simulator run could not be performed.

## Requirements

iOS 17+ / macOS 14+, Swift 6.0+. MIT licensed.
