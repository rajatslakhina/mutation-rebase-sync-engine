import XCTest
@testable import MutationRebaseSync

final class RebaserTests: XCTestCase {

    private let a = ItemID()
    private let b = ItemID()

    func testRebasingEmptyPendingListIsANoop() {
        let base = state(with: [(a, "milk")])
        let result = Rebaser.rebase(pending: [], onto: base)
        XCTAssertEqual(result.projectedState, base)
        XCTAssertTrue(result.survivors.isEmpty)
        XCTAssertTrue(result.report.isNoop)
    }

    func testLocalEditIsReplayedOnTopOfNewCanonicalState() {
        // The server renamed the item; the local edit was authored before that.
        let base = state(with: [(a, "milk (server)")])
        let local = mutation(.setDone(id: a, isDone: true))
        let result = Rebaser.rebase(pending: [local], onto: base)

        XCTAssertEqual(result.projectedState.item(id: a)?.title, "milk (server)")
        XCTAssertEqual(result.projectedState.item(id: a)?.isDone, true, "local intent survives the server's edit")
        XCTAssertEqual(result.report.replayed, [local.id])
        XCTAssertEqual(result.survivors.first?.rebaseCount, 1)
    }

    func testMutationWhoseTargetWasDeletedRemotelyIsQuarantinedNotRetriedForever() {
        var base = state(with: [(a, "milk")])
        base = applying(.delete(id: a), to: base)
        let local = mutation(.setTitle(id: a, title: "oat milk"))

        let result = Rebaser.rebase(pending: [local], onto: base)
        XCTAssertTrue(result.survivors.isEmpty)
        XCTAssertEqual(result.report.quarantined, [QuarantineRecord(id: local.id, reason: .targetDeletedRemotely)])
    }

    func testMutationAlreadyReflectedOnServerIsRetiredNotResent() {
        var base = state(with: [(a, "milk")])
        base = applying(.setDone(id: a, isDone: true), to: base)
        let local = mutation(.setDone(id: a, isDone: true))

        let result = Rebaser.rebase(pending: [local], onto: base)
        XCTAssertTrue(result.survivors.isEmpty)
        XCTAssertEqual(result.report.alreadySatisfied, [local.id])
        XCTAssertTrue(result.report.quarantined.isEmpty)
    }

    func testPoisonMutationIsQuarantinedOnceTheRebaseBudgetIsExhausted() {
        let base = state(with: [(a, "milk")])
        var local = mutation(.setDone(id: a, isDone: true))
        local.rebaseCount = 3

        let result = Rebaser.rebase(pending: [local], onto: base, rebaseBudget: 3)
        XCTAssertEqual(result.report.quarantined.first?.reason, .rebaseBudgetExhausted)
        XCTAssertTrue(result.survivors.isEmpty, "a poison mutation must not keep blocking the queue behind it")
    }

    func testNonPositiveRebaseBudgetIsClampedInsteadOfQuarantiningEverything() {
        let base = state(with: [(a, "milk")])
        let local = mutation(.setDone(id: a, isDone: true))
        for budget in [0, -1, Int.min] {
            let result = Rebaser.rebase(pending: [local], onto: base, rebaseBudget: budget)
            XCTAssertEqual(result.report.replayed, [local.id], "budget \(budget) should clamp to 1, not wipe the queue")
        }
    }

    func testAlreadyTransmittedMutationIsNotQuarantinedForImpossibility() {
        // It may have been applied server-side with only the ack lost. Only the
        // server, via a typed rejection, may retire it on those grounds.
        var base = state(with: [(a, "milk")])
        base = applying(.delete(id: a), to: base)
        let sent = mutation(.setTitle(id: a, title: "oat milk")).markingTransmitted()

        let result = Rebaser.rebase(pending: [sent], onto: base)
        XCTAssertTrue(result.report.quarantined.isEmpty)
        XCTAssertEqual(result.survivors.map(\.id), [sent.id])
    }

    func testTransmittedMutationIsStillSubjectToTheRebaseBudget() {
        var base = state(with: [(a, "milk")])
        base = applying(.delete(id: a), to: base)
        var sent = mutation(.setTitle(id: a, title: "oat milk")).markingTransmitted()
        sent.rebaseCount = 4

        let result = Rebaser.rebase(pending: [sent], onto: base, rebaseBudget: 4)
        XCTAssertEqual(result.report.quarantined.first?.reason, .rebaseBudgetExhausted)
        XCTAssertTrue(result.survivors.isEmpty, "nothing may block the queue indefinitely")
    }

    func testInFlightMutationIsNeverQuarantinedByARebase() {
        // The push may already have been applied server-side; only the push path
        // is allowed to retire an in-flight entry.
        var base = state(with: [(a, "milk")])
        base = applying(.delete(id: a), to: base)
        let inFlight = mutation(.setTitle(id: a, title: "oat milk")).markingTransmitted().with(lifecycle: .syncing)

        let result = Rebaser.rebase(pending: [inFlight], onto: base)
        XCTAssertTrue(result.report.quarantined.isEmpty)
        XCTAssertEqual(result.survivors.map(\.id), [inFlight.id])
    }

    func testQuarantineOfOneMutationDoesNotDropUnrelatedPendingWork() {
        var base = state(with: [(a, "milk"), (b, "eggs")])
        base = applying(.delete(id: a), to: base)
        let doomed = mutation(.setTitle(id: a, title: "oat milk"))
        let healthy = mutation(.setDone(id: b, isDone: true))

        let result = Rebaser.rebase(pending: [doomed, healthy], onto: base)
        XCTAssertEqual(result.report.quarantined.map(\.id), [doomed.id])
        XCTAssertEqual(result.survivors.map(\.id), [healthy.id])
        XCTAssertEqual(result.projectedState.item(id: b)?.isDone, true)
    }

    func testRebaseIsDeterministicForTheSameInputs() {
        let base = state(with: [(a, "milk"), (b, "eggs")])
        let pending = [mutation(.setDone(id: a, isDone: true)), mutation(.setTitle(id: b, title: "12 eggs"))]
        XCTAssertEqual(Rebaser.rebase(pending: pending, onto: base), Rebaser.rebase(pending: pending, onto: base))
    }

    // MARK: - Helpers

    private func mutation(_ kind: MutationKind) -> Mutation {
        Mutation(kind: kind, authoredAt: .zero, baseCursor: .origin)
    }

    private func applying(_ kind: MutationKind, to state: DocumentState) -> DocumentState {
        if case let .applied(next) = Materializer.apply(kind, to: state) { return next }
        return state
    }

    private func state(with items: [(ItemID, String)]) -> DocumentState {
        var state = DocumentState()
        for (id, title) in items {
            state = applying(.create(id: id, title: title), to: state)
        }
        return state
    }
}
