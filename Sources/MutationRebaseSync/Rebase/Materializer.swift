
/// The result of attempting a single intent against a state.
public enum ApplyOutcome: Sendable, Equatable {
    /// The intent changed the state.
    case applied(DocumentState)
    /// The intent was already reflected in the state. Not an error — this is the
    /// expected outcome when a redelivered write reaches a server that already
    /// applied it, and the reason the whole pipeline is safe to retry.
    case alreadySatisfied
    /// The intent can never be applied to this state and must be quarantined.
    case impossible(QuarantineReason)
}

/// Pure, synchronous, total application of intents to state.
///
/// Everything else in this package is orchestration around this one function.
/// Keeping it pure is what makes randomised convergence testing possible: the
/// same inputs always produce the same output, with no clock, no I/O and no
/// actor hops involved.
public enum Materializer {

    public static func apply(_ kind: MutationKind, to state: DocumentState) -> ApplyOutcome {
        switch kind {
        case let .create(id, title):
            if state.isTombstoned(id) {
                // Deleted remotely while the create was still pending. Replaying
                // it would resurrect the row.
                return .impossible(.targetDeletedRemotely)
            }
            if state.item(id: id) != nil {
                return .alreadySatisfied
            }
            var next = state
            next.insert(Item(id: id, title: title))
            return .applied(next)

        case let .setTitle(id, title):
            guard let existing = state.item(id: id) else {
                return .impossible(.targetDeletedRemotely)
            }
            if existing.title == title { return .alreadySatisfied }
            var next = state
            next.update(id: id) { $0.title = title }
            return .applied(next)

        case let .setDone(id, isDone):
            guard let existing = state.item(id: id) else {
                return .impossible(.targetDeletedRemotely)
            }
            if existing.isDone == isDone { return .alreadySatisfied }
            var next = state
            next.update(id: id) { $0.isDone = isDone }
            return .applied(next)

        case let .delete(id):
            guard state.item(id: id) != nil else {
                // Already gone — whether by our own earlier delete or someone
                // else's. The user's intent is satisfied either way.
                return .alreadySatisfied
            }
            var next = state
            next.remove(id: id)
            return .applied(next)
        }
    }

    /// Fold a sequence of intents over a base state, ignoring those that cannot
    /// apply. Used to derive the optimistic local view the UI renders.
    ///
    /// The UI never reads mutated state directly — it reads
    /// `base + replay(pending)`. That single rule is what keeps the optimistic
    /// view and the confirmed view from drifting apart.
    public static func materialize(base: DocumentState, replaying mutations: [Mutation]) -> DocumentState {
        var state = base
        for mutation in mutations {
            if case let .applied(next) = apply(mutation.kind, to: state) {
                state = next
            }
        }
        return state
    }
}
