import XCTest
@testable import MutationRebaseSync

final class LogCompactorTests: XCTestCase {

    private let a = ItemID()
    private let b = ItemID()

    func testEmptyAndSingleEntryLogsAreReturnedUntouched() {
        XCTAssertEqual(LogCompactor.coalesce([]).kept.count, 0)
        XCTAssertFalse(LogCompactor.coalesce([]).didCompact)
        let single = [mutation(.create(id: a, title: "milk"))]
        XCTAssertEqual(LogCompactor.coalesce(single).kept, single)
    }

    func testRepeatedQueuedTitleEditsCollapseToTheLastOne() {
        let first = mutation(.setTitle(id: a, title: "v1"))
        let second = mutation(.setTitle(id: a, title: "v2"))
        let third = mutation(.setTitle(id: a, title: "v3"))
        let result = LogCompactor.coalesce([first, second, third])
        XCTAssertEqual(result.kept.map(\.id), [third.id])
        XCTAssertEqual(result.dropped.count, 2)
    }

    func testRepeatedTogglesCollapseButDoNotCrossItemBoundaries() {
        let onA1 = mutation(.setDone(id: a, isDone: true))
        let onB = mutation(.setDone(id: b, isDone: true))
        let onA2 = mutation(.setDone(id: a, isDone: false))
        let result = LogCompactor.coalesce([onA1, onB, onA2])
        XCTAssertEqual(result.kept.map(\.id), [onB.id, onA2.id])
    }

    func testCreateThenDeleteWhileOfflineAnnihilatesBothAndEverythingBetween() {
        let create = mutation(.create(id: a, title: "typo"))
        let edit = mutation(.setTitle(id: a, title: "typo fixed"))
        let delete = mutation(.delete(id: a))
        let keeper = mutation(.create(id: b, title: "eggs"))
        let result = LogCompactor.coalesce([create, edit, delete, keeper])
        XCTAssertEqual(result.kept.map(\.id), [keeper.id], "work the server never saw does not need to be sent")
    }

    func testInFlightMutationsAreNeverRewritten() {
        // This is the soundness rule. A `.syncing` create may already have been
        // applied server-side, so annihilating it locally would leave the server
        // holding a row the client thinks never existed.
        let create = mutation(.create(id: a, title: "typo")).markingTransmitted().with(lifecycle: .syncing)
        let delete = mutation(.delete(id: a))
        let result = LogCompactor.coalesce([create, delete])
        XCTAssertEqual(result.kept.map(\.id), [create.id, delete.id])
        XCTAssertFalse(result.didCompact)
    }

    func testInFlightEditIsNotCollapsedByALaterQueuedEdit() {
        let inFlight = mutation(.setTitle(id: a, title: "v1")).markingTransmitted().with(lifecycle: .syncing)
        let queued = mutation(.setTitle(id: a, title: "v2"))
        let result = LogCompactor.coalesce([inFlight, queued])
        XCTAssertEqual(result.kept.map(\.id), [inFlight.id, queued.id])
    }

    /// The regression test for the subtlest bug in this design.
    ///
    /// A push that fails puts its entries back in `.queued` so they get retried.
    /// If coalescing keyed off `lifecycle == .queued` alone, a create whose
    /// acknowledgement was merely lost would look identical to one that never
    /// left the device — and a subsequent delete would annihilate the pair. The
    /// server would still hold the row, the next pull would resurrect it, and
    /// the user's delete would be gone with no error anywhere.
    func testRequeuedAfterFailedPushIsStillNotSafeToRewrite() {
        let create = mutation(.create(id: a, title: "typo"))
            .markingTransmitted()
            .with(lifecycle: .queued)
        XCTAssertFalse(create.isSafeToRewrite, "queued is not the same as never-sent")
        let delete = mutation(.delete(id: a))
        let result = LogCompactor.coalesce([create, delete])
        XCTAssertEqual(
            result.kept.map(\.id), [create.id, delete.id],
            "a create the server may already hold must never be annihilated by a later delete"
        )
        XCTAssertFalse(result.didCompact)
    }

    func testTransmittedFlagIsMonotonic() {
        let m = mutation(.setDone(id: a, isDone: true))
        XCTAssertFalse(m.wasTransmitted)
        let sent = m.markingTransmitted()
        XCTAssertTrue(sent.wasTransmitted)
        XCTAssertTrue(sent.with(lifecycle: .queued).wasTransmitted, "there is no way to un-send a request")
        XCTAssertTrue(sent.rebased().wasTransmitted)
    }

    func testResolvedAndQuarantinedEntriesAreNeverDropped() {
        let resolved = mutation(.setTitle(id: a, title: "v1")).with(lifecycle: .resolved)
        let quarantined = mutation(.setTitle(id: a, title: "v2"))
            .with(lifecycle: .quarantined(.targetDeletedRemotely))
        let queued = mutation(.setTitle(id: a, title: "v3"))
        let result = LogCompactor.coalesce([resolved, quarantined, queued])
        XCTAssertEqual(result.kept.count, 3, "history stays inspectable")
    }

    func testCoalescingPreservesRelativeOrderOfSurvivors() {
        let c1 = mutation(.create(id: a, title: "a"))
        let t1 = mutation(.setTitle(id: a, title: "a1"))
        let c2 = mutation(.create(id: b, title: "b"))
        let t2 = mutation(.setTitle(id: a, title: "a2"))
        let result = LogCompactor.coalesce([c1, t1, c2, t2])
        XCTAssertEqual(result.kept.map(\.id), [c1.id, c2.id, t2.id])
    }

    func testCoalescingIsIdempotent() {
        let entries = [
            mutation(.setTitle(id: a, title: "v1")),
            mutation(.setTitle(id: a, title: "v2")),
            mutation(.setDone(id: b, isDone: true))
        ]
        let once = LogCompactor.coalesce(entries).kept
        XCTAssertEqual(LogCompactor.coalesce(once).kept, once)
    }

    private func mutation(_ kind: MutationKind) -> Mutation {
        Mutation(kind: kind, authoredAt: .zero, baseCursor: .origin)
    }
}
