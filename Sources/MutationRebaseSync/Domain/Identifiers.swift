/// A 128-bit random identifier.
///
/// Deliberately not `Foundation.UUID`: the entire core of this package is
/// Foundation-free, so it compiles and runs anywhere Swift does — including a
/// Linux CI container with no Apple SDK. Identity is an implementation detail
/// behind `ItemID`/`MutationID`, so nothing in the public API changes as a
/// result.
public struct RawID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let high: UInt64
    public let low: UInt64

    public init(high: UInt64, low: UInt64) {
        self.high = high
        self.low = low
    }

    /// Client-side identity generation. 128 bits from the system CSPRNG makes a
    /// collision between two offline devices not worth designing around.
    public init() {
        var generator = SystemRandomNumberGenerator()
        self.high = generator.next()
        self.low = generator.next()
    }

    public init<G: RandomNumberGenerator>(using generator: inout G) {
        self.high = generator.next()
        self.low = generator.next()
    }

    /// Short, stable form for logs and demo UI.
    public var description: String {
        let hex = String(high, radix: 16)
        let padded = String(repeating: "0", count: max(0, 16 - hex.count)) + hex
        return String(padded.prefix(4))
    }
}

/// Stable identity for a domain item, minted on the client so an item has a
/// usable identity *before* the server has ever seen it — a prerequisite for
/// optimistic local writes.
public struct ItemID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: RawID

    public init(_ raw: RawID = RawID()) { self.raw = raw }
    public init<G: RandomNumberGenerator>(using generator: inout G) { self.raw = RawID(using: &generator) }

    public var description: String { raw.description }
}

/// The idempotency key for a single mutation.
///
/// `localID` is minted once when the user's intent is captured, and is what lets
/// the server recognise a redelivery of work it has already applied — turning
/// at-least-once transport delivery into effectively-once application.
///
/// `version` is **always 0 today**, and that is worth stating rather than
/// dressing up: this engine's rebase replays a mutation's payload unchanged, so
/// no mutation is ever re-authored. The field is part of the key so that adding
/// payload rewriting later cannot silently reuse a key the server has already
/// resolved — a change that would otherwise be invisible until it corrupted
/// someone's data in production.
public struct MutationID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let localID: RawID
    public let version: Int

    public init(localID: RawID = RawID(), version: Int = 0) {
        self.localID = localID
        self.version = version
    }

    public var description: String { "\(localID)#v\(version)" }
}

/// A client-local logical clock reading.
///
/// Not a wall-clock timestamp, and that is the point. Device clocks disagree,
/// jump when the user changes timezone, and are trivially spoofed — ordering a
/// distributed protocol by them is the single most common way an offline-first
/// design goes wrong. Authoring order here is expressed as a monotonic counter
/// owned by the client; canonical ordering is the server's job and is expressed
/// by `SyncCursor`.
public struct LogicalTime: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public let tick: UInt64

    public init(_ tick: UInt64) { self.tick = tick }

    public static let zero = LogicalTime(0)

    public func next() -> LogicalTime {
        // Saturating rather than wrapping: a counter that wraps would silently
        // reorder the log. At one tick per mutation, UInt64.max is unreachable
        // in practice, but "unreachable" is not a correctness argument.
        tick == UInt64.max ? self : LogicalTime(tick + 1)
    }

    public static func < (lhs: LogicalTime, rhs: LogicalTime) -> Bool { lhs.tick < rhs.tick }

    public var description: String { "t\(tick)" }
}

/// A server-assigned, monotonically increasing position in the canonical change
/// log. The client stores the highest cursor it has fully applied; every pull is
/// expressed relative to it.
public struct SyncCursor: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public let value: Int

    public init(_ value: Int) { self.value = value }

    /// The position of a client that has never successfully pulled.
    public static let origin = SyncCursor(0)

    public static func < (lhs: SyncCursor, rhs: SyncCursor) -> Bool { lhs.value < rhs.value }

    public var description: String { "@\(value)" }
}
