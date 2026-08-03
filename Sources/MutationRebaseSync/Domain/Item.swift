
/// The demo domain entity: one row of a shared checklist.
///
/// The domain is deliberately small. The interesting engineering in this package
/// is not the entity — it is the log, the rebase loop and the delivery
/// guarantees around it, all of which are entity-agnostic.
public struct Item: Sendable, Equatable, Codable, Identifiable {
    public let id: ItemID
    public var title: String
    public var isDone: Bool

    public init(id: ItemID, title: String, isDone: Bool = false) {
        self.id = id
        self.title = title
        self.isDone = isDone
    }
}
