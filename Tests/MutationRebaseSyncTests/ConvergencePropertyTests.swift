import XCTest
@testable import MutationRebaseSync

/// The property that actually matters, expressed as a randomised replay.
///
/// Individual unit tests pin down behaviours the design intends. They cannot
/// tell you whether an *interleaving* you did not imagine breaks convergence.
/// This suite runs 233 seeded scenarios — 232 randomised interleavings of local
/// edits, concurrent remote edits and injected transport faults, plus one
/// zero-operation degenerate case — and asserts
/// the one invariant the whole design exists to provide:
///
/// **once the network stops failing and sync runs to quiescence, the client's
/// confirmed state equals the server's canonical state.**
///
/// A failing seed is a complete, replayable bug report.
final class ConvergencePropertyTests: XCTestCase {

    func testClientAndServerConvergeAcrossRandomisedInterleavings() async throws {
        for seed in UInt64(1)...120 {
            try await runScenario(seed: seed, operations: 25, faults: .flaky)
        }
    }

    func testConvergenceHoldsUnderAHostileNetwork() async throws {
        let hostile = FaultProfile(lostAckRate: 0.5, pushFailureRate: 0.4, pullFailureRate: 0.4)
        for seed in UInt64(500)...560 {
            try await runScenario(seed: seed, operations: 20, faults: hostile)
        }
    }

    func testConvergenceHoldsWhenTheServerRejectsSomeWrites() async throws {
        let picky = FaultProfile(lostAckRate: 0.1, pushFailureRate: 0.1, rejectionRate: 0.25)
        for seed in UInt64(900)...950 {
            try await runScenario(seed: seed, operations: 20, faults: picky)
        }
    }

    func testZeroOperationScenarioConverges() async throws {
        try await runScenario(seed: 7, operations: 0, faults: .flaky)
    }

    // MARK: - Scenario runner

    private func runScenario(
        seed: UInt64,
        operations: Int,
        faults: FaultProfile,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        var rng = DeterministicRandom(seed: seed)
        let server = SimulatedServer(seed: seed &* 31, faults: faults)
        let engine = SyncReconciler(log: InMemoryMutationLogStore(capacity: 1_000), transport: server)
        var knownIDs: [ItemID] = []

        for _ in 0..<max(0, operations) {
            switch rng.index(below: 6) {
            case 0:
                let id = ItemID(using: &rng)
                knownIDs.append(id)
                try? await engine.enqueue(.create(id: id, title: "item-\(id)"))
            case 1 where !knownIDs.isEmpty:
                let id = knownIDs[rng.index(below: knownIDs.count)]
                try? await engine.enqueue(.setTitle(id: id, title: "t\(rng.index(below: 1000))"))
            case 2 where !knownIDs.isEmpty:
                let id = knownIDs[rng.index(below: knownIDs.count)]
                try? await engine.enqueue(.setDone(id: id, isDone: rng.chance(0.5)))
            case 3 where !knownIDs.isEmpty:
                let id = knownIDs[rng.index(below: knownIDs.count)]
                try? await engine.enqueue(.delete(id: id))
            case 4 where !knownIDs.isEmpty:
                // A second device edits canonical state concurrently.
                let id = knownIDs[rng.index(below: knownIDs.count)]
                if rng.chance(0.5) {
                    await server.applyRemoteChange(.setTitle(id: id, title: "remote-\(rng.index(below: 1000))"))
                } else {
                    await server.applyRemoteChange(.delete(id: id))
                }
            default:
                _ = await engine.sync()
            }
        }

        // Quiesce: the network recovers and sync runs until there is nothing
        // left to do. Bounded so a non-converging design fails fast instead of
        // hanging the suite.
        await server.setFaults(.reliable)
        var passes = 0
        while passes < 60 {
            let pending = await engine.pendingMutations()
            let report = await engine.sync()
            if pending.isEmpty, report.succeeded, report.pulledChangeCount == 0, report.rebase?.isNoop ?? true {
                break
            }
            passes += 1
        }

        let clientState = await engine.confirmedState()
        let serverState = await server.canonicalState
        XCTAssertTrue(
            clientState.hasSameContent(as: serverState),
            """
            seed \(seed) did not converge after \(passes) quiescing passes.
            client: \(clientState.orderedItems.map { "\($0.id):\($0.title):\($0.isDone)" })
            server: \(serverState.orderedItems.map { "\($0.id):\($0.title):\($0.isDone)" })
            """,
            file: file,
            line: line
        )

        let projected = await engine.projectedState()
        XCTAssertTrue(
            projected.hasSameContent(as: clientState),
            "seed \(seed): with nothing pending, the optimistic view must equal the confirmed view",
            file: file,
            line: line
        )

        let stillPending = await engine.pendingMutations()
        XCTAssertTrue(stillPending.isEmpty, "seed \(seed): queue did not drain", file: file, line: line)
    }
}
