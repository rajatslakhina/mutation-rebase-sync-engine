#if canImport(SwiftUI)
import Observation
import SwiftUI
import MutationRebaseSync

/// One line of the activity feed, with a stable identity.
///
/// The feed prepends, so positional identity would reshuffle every row's ID on
/// every new entry and defeat SwiftUI's diffing entirely.
public struct ActivityEntry: Identifiable, Sendable, Equatable {
    public let id: UInt64
    public let message: String

    public init(id: UInt64, message: String) {
        self.id = id
        self.message = message
    }
}

/// How unreliable the simulated network is in the demo.
///
/// Deliberately declared at file scope rather than nested inside `SyncDemoModel`:
/// a type nested in a `@MainActor` type inherits that isolation, which then
/// collides with `CaseIterable`'s nonisolated `allCases` requirement and with
/// using it as a `Picker` tag from a nonisolated context.
public enum NetworkQuality: String, CaseIterable, Sendable {
    case online = "Online"
    case flaky = "Flaky"
    case offline = "Offline"

    var profile: FaultProfile {
        switch self {
        case .online: return .reliable
        case .flaky: return .flaky
        case .offline: return FaultProfile(pushFailureRate: 1.0, pullFailureRate: 1.0)
        }
    }
}

/// Bridges the actor-isolated engine to SwiftUI.
///
/// Everything user-visible is a snapshot published from the main actor; the
/// engine itself stays behind its actor boundary. The view never touches the
/// log or the reconciler directly, which is what keeps the "UI renders
/// base + replayed pending, nothing else" rule enforceable.
/// The deployment target is iOS 17, so this uses `@Observable` rather than
/// `ObservableObject`: invalidation is scoped to the properties a view actually
/// reads, instead of firing one `objectWillChange` for the whole view tree on
/// every refresh.
@MainActor
@Observable
public final class SyncDemoModel {

    public private(set) var projected: [Item] = []
    public private(set) var canonical: [Item] = []
    public private(set) var logEntries: [Mutation] = []
    public private(set) var activity: [ActivityEntry] = []
    public private(set) var cursorLabel: String = "@0"
    public private(set) var isSyncing = false
    /// Plain stored property, deliberately with no `didSet`.
    ///
    /// `@Observable` rewrites every stored, mutable property into accessors,
    /// which cannot coexist with a property observer — the observer would be
    /// dropped and the side effect would silently never run. The view drives it
    /// explicitly via `.onChange` instead.
    public var network: NetworkQuality = .online

    private let server: SimulatedServer
    private let engine: SyncReconciler
    private var nextRowNumber = 1
    private var nextActivityID: UInt64 = 0

    public init() {
        let server = SimulatedServer(seed: 20_260_803, faults: .reliable)
        self.server = server
        self.engine = SyncReconciler(
            log: InMemoryMutationLogStore(capacity: 200),
            transport: server,
            configuration: SyncConfiguration(pushBatchSize: 10, rebaseBudget: 6)
        )
    }

    // MARK: - Intents from the UI

    public func addRow() async {
        let title = "Item \(nextRowNumber)"
        nextRowNumber += 1
        await enqueue(.create(id: ItemID(), title: title), describedAs: "queued create “\(title)”")
    }

    public func toggle(_ item: Item) async {
        await enqueue(
            .setDone(id: item.id, isDone: !item.isDone),
            describedAs: "queued done=\(!item.isDone) on \(item.id)"
        )
    }

    public func rename(_ item: Item) async {
        let renamed = item.title.hasSuffix("′") ? item.title + "′" : item.title + " ′"
        await enqueue(.setTitle(id: item.id, title: renamed), describedAs: "queued rename of \(item.id)")
    }

    public func delete(_ item: Item) async {
        await enqueue(.delete(id: item.id), describedAs: "queued delete of \(item.id)")
    }

    /// Simulates a second device changing canonical state behind this client's
    /// back — the situation the rebase loop exists for.
    public func simulateRemoteEdit() async {
        let targets = await server.canonicalState.orderedItems
        guard let victim = targets.first else {
            await server.applyRemoteChange(.create(id: ItemID(), title: "Remote row"))
            note("other device: created a row")
            await refresh()
            return
        }
        if victim.title.contains("[remote]") {
            await server.applyRemoteChange(.delete(id: victim.id))
            note("other device: deleted \(victim.id)")
        } else {
            await server.applyRemoteChange(.setTitle(id: victim.id, title: victim.title + " [remote]"))
            note("other device: renamed \(victim.id)")
        }
        await refresh()
    }

    public func syncNow() async {
        guard !isSyncing else { return }
        isSyncing = true
        let report = await engine.sync()
        note("sync — " + report.summary)
        // Both quarantine paths are reported. The server-rejection path is the
        // dominant one for "someone else deleted this row", so omitting it would
        // hide the demo's most interesting outcome.
        for rejection in report.rejected {
            note("quarantined \(rejection.id): \(rejection.reason.label)")
        }
        for record in report.rebase?.quarantined ?? [] {
            note("quarantined \(record.id): \(record.reason.label)")
        }
        await refresh()
        isSyncing = false
    }

    public func refresh() async {
        projected = await engine.projectedState().orderedItems
        canonical = await server.canonicalState.orderedItems
        logEntries = Array(await engine.auditTrail().reversed())
        cursorLabel = await engine.confirmedState().cursor.description
    }

    // MARK: - Internals

    private func enqueue(_ kind: MutationKind, describedAs description: String) async {
        do {
            try await engine.enqueue(kind)
            note(description)
        } catch {
            note("rejected locally — \(error)")
        }
        await refresh()
    }

    public func applyNetworkQuality() async {
        await server.setFaults(network.profile)
        note("network → \(network.rawValue)")
    }

    private func note(_ message: String) {
        nextActivityID += 1
        activity.insert(ActivityEntry(id: nextActivityID, message: message), at: 0)
        if activity.count > 40 { activity.removeLast(activity.count - 40) }
    }
}
#endif
