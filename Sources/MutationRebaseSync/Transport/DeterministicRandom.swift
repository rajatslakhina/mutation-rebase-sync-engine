
/// A seeded, portable PRNG (SplitMix64).
///
/// `SystemRandomNumberGenerator` would make failure injection unreproducible,
/// which defeats the point: the only way to test a distributed protocol honestly
/// is to replay the exact interleaving that broke it. A failing seed here is a
/// complete, self-contained bug report.
public struct DeterministicRandom: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        // Zero is a legal seed for SplitMix64 — the constant increment below
        // guarantees the sequence still advances.
        self.state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Returns true with the given probability. Values outside 0...1 are clamped
    /// rather than producing undefined behaviour.
    public mutating func chance(_ probability: Double) -> Bool {
        let p = min(max(probability, 0), 1)
        if p <= 0 { return false }
        if p >= 1 { return true }
        return Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0) < p
    }

    /// Uniform value in `0..<upperBound`. Returns 0 for a non-positive bound
    /// instead of trapping on a modulo by zero.
    public mutating func index(below upperBound: Int) -> Int {
        guard upperBound > 0 else { return 0 }
        return Int(next() % UInt64(upperBound))
    }
}
