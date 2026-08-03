import XCTest
@testable import MutationRebaseSync

final class LogStoreTests: XCTestCase {

    func testAppendingBeyondCapacityThrowsInsteadOfGrowingWithoutBound() async throws {
        let store = InMemoryMutationLogStore(capacity: 2)
        try await store.append(make())
        try await store.append(make())
        do {
            try await store.append(make())
            XCTFail("expected the pending ceiling to be enforced")
        } catch let error as SyncError {
            XCTAssertEqual(error, .logAtCapacity(pending: 2, capacity: 2))
        }
    }

    func testNonPositiveCapacityIsClampedRatherThanTrapping() async throws {
        for capacity in [0, -5, Int.min] {
            let store = InMemoryMutationLogStore(capacity: capacity)
            try await store.append(make())
            let pending = await store.pending()
            XCTAssertEqual(pending.count, 1, "capacity \(capacity) should clamp to 1")
        }
    }

    func testResolvedEntriesFreeCapacityForNewWork() async throws {
        let store = InMemoryMutationLogStore(capacity: 1)
        let first = make()
        try await store.append(first)
        await store.replaceAll(with: [first.with(lifecycle: .resolved)])
        try await store.append(make())
        let pending = await store.pending()
        XCTAssertEqual(pending.count, 1)
    }

    func testCompactionRemovesResolvedEntriesOnlyAndKeepsQuarantinedHistory() async {
        let store = InMemoryMutationLogStore()
        let resolved = make().with(lifecycle: .resolved)
        let quarantined = make().with(lifecycle: .quarantined(.targetDeletedRemotely))
        let queued = make()
        await store.replaceAll(with: [resolved, quarantined, queued])

        let removed = await store.compactResolved(upTo: SyncCursor(10))
        XCTAssertEqual(removed, 1)
        let remaining = await store.all()
        XCTAssertEqual(remaining.map(\.id), [quarantined.id, queued.id])
    }

    func testCompactingAnEmptyLogRemovesNothingAndDoesNotCrash() async {
        let store = InMemoryMutationLogStore()
        let removed = await store.compactResolved(upTo: SyncCursor(99))
        XCTAssertEqual(removed, 0)
        let all = await store.all()
        XCTAssertTrue(all.isEmpty)
    }

    func testUpdateAppliesTheTransformAndReportsWhatItRemoved() async {
        let store = InMemoryMutationLogStore()
        let keep = make()
        let drop = make()
        await store.replaceAll(with: [keep, drop])

        let result = await store.update { entries in entries.filter { $0.id == keep.id } }
        XCTAssertEqual(result.before.map(\.id), [keep.id, drop.id])
        XCTAssertEqual(result.after.map(\.id), [keep.id])
        XCTAssertEqual(result.removed, [drop.id])
    }

    func testUpdateOnAnEmptyLogIsSafeAndReportsNoRemovals() async {
        let store = InMemoryMutationLogStore()
        let result = await store.update { $0 }
        XCTAssertTrue(result.before.isEmpty)
        XCTAssertTrue(result.after.isEmpty)
        XCTAssertTrue(result.removed.isEmpty)
    }

    private func make() -> Mutation {
        Mutation(kind: .create(id: ItemID(), title: "x"), authoredAt: .zero, baseCursor: .origin)
    }
}
