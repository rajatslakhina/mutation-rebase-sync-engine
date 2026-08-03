
/// A materialised view of the checklist at a particular cursor.
///
/// Storage is a dictionary plus an explicit order array. Every read of a
/// specific item goes through the dictionary, so no code path in this package
/// indexes an array with an integer it computed itself — the single largest
/// source of runtime crashes in list-rendering code.
public struct DocumentState: Sendable, Equatable, Codable {
    private var itemsByID: [ItemID: Item]
    private var order: [ItemID]
    /// Deletions are remembered, not forgotten. Without tombstones, a pending
    /// `create` replayed after a remote `delete` would silently resurrect the
    /// row — the classic "deleted item comes back" sync bug.
    private var tombstones: Set<ItemID>
    public private(set) var cursor: SyncCursor

    public init(cursor: SyncCursor = .origin) {
        self.itemsByID = [:]
        self.order = []
        self.tombstones = []
        self.cursor = cursor
    }

    /// Builds a snapshot from the outside.
    ///
    /// Needed because `PullResponse.fullResync` carries a `DocumentState`, so any
    /// transport implemented outside this package must be able to construct one
    /// without going through `Codable` or replaying synthetic intents.
    /// Duplicate ids in `items` keep their first occurrence, so a malformed
    /// server payload degrades rather than corrupting the order array.
    public init(items: [Item], tombstones: Set<ItemID> = [], cursor: SyncCursor = .origin) {
        var byID: [ItemID: Item] = [:]
        var order: [ItemID] = []
        for item in items where byID[item.id] == nil && !tombstones.contains(item.id) {
            byID[item.id] = item
            order.append(item.id)
        }
        self.itemsByID = byID
        self.order = order
        self.tombstones = tombstones
        self.cursor = cursor
    }

    // MARK: - Reads

    /// Items in stable insertion order. Built by lookup, never by index maths,
    /// so it cannot trap on an out-of-range index.
    public var orderedItems: [Item] {
        order.compactMap { itemsByID[$0] }
    }

    public var count: Int { order.count }
    public var isEmpty: Bool { order.isEmpty }

    public func item(id: ItemID) -> Item? { itemsByID[id] }
    public func isTombstoned(_ id: ItemID) -> Bool { tombstones.contains(id) }
    public var tombstoneIDs: Set<ItemID> { tombstones }

    /// Bounds-checked positional access for UI code that only has an index.
    /// Returns `nil` rather than trapping for negative or out-of-range values.
    public func item(at index: Int) -> Item? {
        guard index >= 0, index < order.count else { return nil }
        return itemsByID[order[index]]
    }

    // MARK: - Writes (package-internal; all state transitions go through Materializer)

    mutating func insert(_ item: Item) {
        if itemsByID[item.id] == nil {
            order.append(item.id)
        }
        itemsByID[item.id] = item
    }

    mutating func update(id: ItemID, _ transform: (inout Item) -> Void) {
        guard var existing = itemsByID[id] else { return }
        transform(&existing)
        itemsByID[id] = existing
    }

    mutating func remove(id: ItemID) {
        itemsByID.removeValue(forKey: id)
        order.removeAll { $0 == id }
        tombstones.insert(id)
    }

    mutating func advance(to newCursor: SyncCursor) {
        // Cursors only move forward. A server replaying an older change must not
        // be able to rewind the client's position.
        if newCursor > cursor { cursor = newCursor }
    }

    /// Equality that ignores the cursor — used by convergence assertions, where
    /// "the client and server agree on the data" is the property under test.
    public func hasSameContent(as other: DocumentState) -> Bool {
        orderedItems == other.orderedItems
    }
}
