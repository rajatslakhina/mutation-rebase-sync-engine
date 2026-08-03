import XCTest
@testable import MutationRebaseSync

final class MaterializerTests: XCTestCase {

    private let a = ItemID()
    private let b = ItemID()

    func testCreateInsertsItem() {
        let result = Materializer.apply(.create(id: a, title: "milk"), to: DocumentState())
        guard case let .applied(state) = result else { return XCTFail("expected applied, got \(result)") }
        XCTAssertEqual(state.count, 1)
        XCTAssertEqual(state.item(id: a)?.title, "milk")
    }

    func testCreateOfExistingItemIsAlreadySatisfiedNotDuplicate() {
        var state = DocumentState()
        if case let .applied(next) = Materializer.apply(.create(id: a, title: "milk"), to: state) { state = next }
        let redelivered = Materializer.apply(.create(id: a, title: "milk"), to: state)
        XCTAssertEqual(redelivered, .alreadySatisfied)
        // Assert on the state produced *by the redelivery*, not the one before
        // it: `.alreadySatisfied` carries no payload, so the row count has to be
        // checked against the folded result to mean anything.
        let folded = Materializer.materialize(
            base: state,
            replaying: [mutation(.create(id: a, title: "milk"))]
        )
        XCTAssertEqual(folded.count, 1, "a redelivered create must not duplicate the row")
        XCTAssertEqual(folded.orderedItems.map(\.title), ["milk"])
    }

    func testCreateOnTombstonedItemIsImpossible() {
        var state = DocumentState()
        if case let .applied(next) = Materializer.apply(.create(id: a, title: "milk"), to: state) { state = next }
        if case let .applied(next) = Materializer.apply(.delete(id: a), to: state) { state = next }
        XCTAssertEqual(
            Materializer.apply(.create(id: a, title: "milk"), to: state),
            .impossible(.targetDeletedRemotely),
            "replaying a create after a remote delete would resurrect the row"
        )
    }

    func testEditOnMissingItemIsImpossibleRatherThanCrashing() {
        let state = DocumentState()
        XCTAssertEqual(Materializer.apply(.setTitle(id: a, title: "x"), to: state), .impossible(.targetDeletedRemotely))
        XCTAssertEqual(Materializer.apply(.setDone(id: a, isDone: true), to: state), .impossible(.targetDeletedRemotely))
    }

    func testDeleteOfMissingItemIsAlreadySatisfied() {
        XCTAssertEqual(Materializer.apply(.delete(id: a), to: DocumentState()), .alreadySatisfied)
    }

    func testNoOpEditIsAlreadySatisfied() {
        var state = DocumentState()
        if case let .applied(next) = Materializer.apply(.create(id: a, title: "milk"), to: state) { state = next }
        XCTAssertEqual(Materializer.apply(.setTitle(id: a, title: "milk"), to: state), .alreadySatisfied)
        XCTAssertEqual(Materializer.apply(.setDone(id: a, isDone: false), to: state), .alreadySatisfied)
    }

    func testMaterializeOverEmptyMutationListReturnsBaseUnchanged() {
        let base = DocumentState()
        XCTAssertEqual(Materializer.materialize(base: base, replaying: []), base)
    }

    func testMaterializeSkipsInapplicableMutationsInsteadOfAborting() {
        let mutations = [
            mutation(.setTitle(id: b, title: "orphan")),   // target never existed
            mutation(.create(id: a, title: "eggs")),
            mutation(.setDone(id: a, isDone: true))
        ]
        let state = Materializer.materialize(base: DocumentState(), replaying: mutations)
        XCTAssertEqual(state.count, 1)
        XCTAssertEqual(state.item(id: a)?.isDone, true)
    }

    // MARK: - Bounds and empty-state safety

    func testPositionalAccessIsBoundsCheckedForNegativeAndOutOfRangeIndices() {
        var state = DocumentState()
        if case let .applied(next) = Materializer.apply(.create(id: a, title: "only"), to: state) { state = next }
        XCTAssertEqual(state.item(at: 0)?.title, "only")
        XCTAssertNil(state.item(at: -1))
        XCTAssertNil(state.item(at: Int.min))
        XCTAssertNil(state.item(at: 1))
        XCTAssertNil(state.item(at: Int.max))
    }

    func testEmptyStateReadsAreSafe() {
        let state = DocumentState()
        XCTAssertTrue(state.isEmpty)
        XCTAssertEqual(state.count, 0)
        XCTAssertTrue(state.orderedItems.isEmpty)
        XCTAssertNil(state.item(at: 0))
        XCTAssertNil(state.item(id: a))
    }

    func testOrderIsStableAcrossEditsAndDeletes() {
        var state = DocumentState()
        let c = ItemID()
        for (id, title) in [(a, "one"), (b, "two"), (c, "three")] {
            if case let .applied(next) = Materializer.apply(.create(id: id, title: title), to: state) { state = next }
        }
        if case let .applied(next) = Materializer.apply(.setTitle(id: a, title: "ONE"), to: state) { state = next }
        if case let .applied(next) = Materializer.apply(.delete(id: b), to: state) { state = next }
        XCTAssertEqual(state.orderedItems.map(\.title), ["ONE", "three"])
        XCTAssertNil(state.item(at: 2))
    }

    private func mutation(_ kind: MutationKind) -> Mutation {
        Mutation(kind: kind, authoredAt: .zero, baseCursor: .origin)
    }
}
