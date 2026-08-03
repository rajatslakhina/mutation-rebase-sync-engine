#if canImport(SwiftUI)
import SwiftUI
import MutationRebaseSync

/// Bridges the actor-isolated engine to SwiftUI.
///
/// Everything user-visible is a snapshot published from the main actor; the
/// engine itself stays behind its actor boundary. The view never touches the
/// log or the reconciler directly, which is what keeps the "UI renders
/// base + replayed pending, nothing else" rule enforceable.
@MainActor
public final class SyncDemoModel: ObservableObject {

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

    @Published public private(set) var projected: [Item] = []
    @Published public private(set) var canonical: [Item] = []
    @Published public private(set) var logEntries: [Mutation] = []
    @Published public private(set) var activity: [String] = []
    @Published public private(set) var cursorLabel: String = "@0"
    @Published public private(set) var isSyncing = false
    @Published public var network: NetworkQuality = .online {
        didSet { Task { await applyNetworkQuality() } }
    }

    private let server: SimulatedServer
    private let engine: SyncReconciler
    private var nextRowNumber = 1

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
        if let rebase = report.rebase, !rebase.quarantined.isEmpty {
            for record in rebase.quarantined {
                note("quarantined \(record.id): \(record.reason.label)")
            }
        }
        await refresh()
        isSyncing = false
    }

    public func refresh() async {
        projected = await engine.projectedState().orderedItems
        canonical = await server.canonicalState.orderedItems
        logEntries = await engine.auditTrail().reversed()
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

    private func applyNetworkQuality() async {
        await server.setFaults(network.profile)
        note("network → \(network.rawValue)")
    }

    private func note(_ message: String) {
        activity.insert(message, at: 0)
        if activity.count > 40 { activity.removeLast(activity.count - 40) }
    }
}
#endif
