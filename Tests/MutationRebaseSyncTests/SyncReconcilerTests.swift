import XCTest
@testable import MutationRebaseSync

final class SyncReconcilerTests: XCTestCase {

    func testHappyPathPushesLocalWorkAndConfirmsIt() async throws {
        let server = SimulatedServer()
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: server)
        let id = ItemID()
        try await engine.enqueue(.create(id: id, title: "milk"))

        let report = await engine.sync()
        XCTAssertTrue(report.succeeded, report.failure ?? "")
        XCTAssertEqual(report.accepted.count, 1)
        let confirmed = await engine.confirmedState()
        XCTAssertEqual(confirmed.item(id: id)?.title, "milk")
        let pending = await engine.pendingMutations()
        XCTAssertTrue(pending.isEmpty)
    }

    func testProjectedStateShowsLocalWorkBeforeItIsConfirmed() async throws {
        let server = SimulatedServer()
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: server)
        let id = ItemID()
        try await engine.enqueue(.create(id: id, title: "milk"))

        let confirmed = await engine.confirmedState()
        let projected = await engine.projectedState()
        XCTAssertTrue(confirmed.isEmpty, "nothing is confirmed until the server says so")
        XCTAssertEqual(projected.item(id: id)?.title, "milk", "the user sees their edit immediately")
    }

    func testLostAckIsRecoveredWithoutApplyingTheMutationTwice() async throws {
        // The server applies the write, then the response is lost. The client
        // must retry; the server must recognise the idempotency key.
        let server = SimulatedServer(seed: 1, faults: FaultProfile(lostAckRate: 1.0))
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: server)
        let id = ItemID()
        try await engine.enqueue(.create(id: id, title: "milk"))

        let first = await engine.sync()
        XCTAssertFalse(first.succeeded, "the ack was lost, so the pass must report failure")
        var stillPending = await engine.pendingMutations()
        XCTAssertEqual(stillPending.count, 1, "a lost ack must not lose the user's edit")

        await server.setFaults(.reliable)
        let second = await engine.sync()
        XCTAssertEqual(second.duplicates.count, 1, "the retry is recognised, not re-applied")
        XCTAssertTrue(second.accepted.isEmpty)
        let canonical = await server.canonicalState
        XCTAssertEqual(canonical.count, 1, "exactly one row exists server-side")
        stillPending = await engine.pendingMutations()
        XCTAssertTrue(stillPending.isEmpty)
    }

    func testPushFailureLeavesWorkQueuedRatherThanDroppingIt() async throws {
        let server = SimulatedServer(seed: 2, faults: FaultProfile(pushFailureRate: 1.0))
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: server)
        try await engine.enqueue(.create(id: ItemID(), title: "milk"))

        let report = await engine.sync()
        XCTAssertFalse(report.succeeded)
        let pending = await engine.pendingMutations()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.lifecycle, .queued, "failed work returns to the queue, it does not stay stuck in flight")
    }

    func testRemoteEditAndLocalEditBothSurviveARebase() async throws {
        let server = SimulatedServer()
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: server)
        let id = ItemID()
        try await engine.enqueue(.create(id: id, title: "milk"))
        _ = await engine.sync()

        // Another device renames the row while this client toggles it offline.
        await server.applyRemoteChange(.setTitle(id: id, title: "oat milk"))
        try await engine.enqueue(.setDone(id: id, isDone: true))

        let report = await engine.sync()
        XCTAssertTrue(report.succeeded, report.failure ?? "")
        let confirmed = await engine.confirmedState()
        XCTAssertEqual(confirmed.item(id: id)?.title, "oat milk", "the remote rename is not clobbered")
        XCTAssertEqual(confirmed.item(id: id)?.isDone, true, "the local toggle is not lost")
    }

    func testEditToARemotelyDeletedItemIsQuarantinedNotRetriedForever() async throws {
        let server = SimulatedServer()
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: server)
        let id = ItemID()
        try await engine.enqueue(.create(id: id, title: "milk"))
        _ = await engine.sync()

        await server.applyRemoteChange(.delete(id: id))
        try await engine.enqueue(.setTitle(id: id, title: "oat milk"))
        _ = await engine.sync()

        let trail = await engine.auditTrail()
        let quarantined = trail.filter {
            if case .quarantined = $0.lifecycle { return true }
            return false
        }
        XCTAssertEqual(quarantined.count, 1)
        XCTAssertEqual(quarantined.first?.lifecycle, .quarantined(.targetDeletedRemotely))
        let pending = await engine.pendingMutations()
        XCTAssertTrue(pending.isEmpty, "a doomed write must stop occupying the queue")
    }

    func testCursorExpiryTriggersFullResyncInsteadOfStrandingTheClient() async throws {
        let server = SimulatedServer()
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: server)
        let id = ItemID()
        await server.applyRemoteChange(.create(id: id, title: "server row"))
        // The server compacts past the client's cursor, so no delta can be built.
        await server.compactHistory(below: SyncCursor(99))

        let report = await engine.sync()
        XCTAssertTrue(report.didFullResync)
        let confirmed = await engine.confirmedState()
        XCTAssertEqual(confirmed.item(id: id)?.title, "server row")
    }

    func testBatchSizeBoundsASinglePush() async throws {
        let server = SimulatedServer()
        let engine = SyncReconciler(
            log: InMemoryMutationLogStore(),
            transport: server,
            configuration: SyncConfiguration(pushBatchSize: 2)
        )
        for index in 0..<5 {
            try await engine.enqueue(.create(id: ItemID(), title: "row \(index)"))
        }
        let report = await engine.sync()
        XCTAssertEqual(report.pushed.count, 2)
    }

    func testSyncingAnEmptyLogAgainstAnEmptyServerIsASafeNoop() async {
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: SimulatedServer())
        let report = await engine.sync()
        XCTAssertTrue(report.succeeded)
        XCTAssertTrue(report.pushed.isEmpty)
        let state = await engine.projectedState()
        XCTAssertTrue(state.isEmpty)
        XCTAssertNil(state.item(at: 0))
    }

    func testOfflineBurstIsCoalescedBeforeItReachesTheNetwork() async throws {
        let server = SimulatedServer()
        let engine = SyncReconciler(log: InMemoryMutationLogStore(), transport: server)
        let id = ItemID()
        try await engine.enqueue(.create(id: id, title: "v1"))
        _ = await engine.sync()

        for version in 2...20 {
            try await engine.enqueue(.setTitle(id: id, title: "v\(version)"))
        }
        let report = await engine.sync()
        XCTAssertEqual(report.pushed.count, 1, "19 queued renames collapse into one write")
        XCTAssertEqual(report.coalesced.count, 18)
        let confirmed = await engine.confirmedState()
        XCTAssertEqual(confirmed.item(id: id)?.title, "v20")
    }

    func testLogCapacityIsSurfacedToTheCallerRatherThanSwallowed() async throws {
        let engine = SyncReconciler(
            log: InMemoryMutationLogStore(capacity: 1),
            transport: SimulatedServer(seed: 3, faults: FaultProfile(pushFailureRate: 1.0))
        )
        try await engine.enqueue(.create(id: ItemID(), title: "first"))
        do {
            try await engine.enqueue(.create(id: ItemID(), title: "second"))
            XCTFail("expected the pending ceiling to be enforced")
        } catch let error as SyncError {
            guard case .logAtCapacity = error else { return XCTFail("wrong error: \(error)") }
        }
    }
}
