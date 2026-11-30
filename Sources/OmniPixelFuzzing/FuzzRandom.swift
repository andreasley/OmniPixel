import Foundation

/// A deterministic generator, so a failing case can be replayed from its seed
/// alone. xorshift64 is more than enough for shuffling bytes around.
public struct FuzzRandom: Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    public mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    /// A value in `0..<bound`, or zero if the range is empty.
    public mutating func below(_ bound: Int) -> Int {
        bound <= 0 ? 0 : Int(next() % UInt64(bound))
    }

    public mutating func byte() -> UInt8 {
        UInt8(truncatingIfNeeded: next())
    }

    public mutating func chance(oneIn odds: Int) -> Bool {
        below(odds) == 0
    }
}

/// How a valid file gets corrupted. Each kind targets a different sort of
/// decoder assumption: noise finds arithmetic mistakes, length changes find
/// missing end-of-input checks, and field overwrites point a reader off the end
/// of its buffer.
public enum FuzzMutation: CaseIterable, Sendable {
    case bitFlips
    case byteWrites
    case truncate
    case extend
    case duplicateRun
    case deleteRun
    case overwriteField

    public func apply(to bytes: [UInt8], using random: inout FuzzRandom) -> [UInt8] {
        var bytes = bytes
        guard !bytes.isEmpty else { return bytes }

        switch self {
        case .bitFlips:
            for _ in 0..<(1 + random.below(24)) {
                let index = random.below(bytes.count)
                bytes[index] ^= UInt8(1 << random.below(8))
            }
        case .byteWrites:
            for _ in 0..<(1 + random.below(12)) {
                bytes[random.below(bytes.count)] = random.byte()
            }
        case .truncate:
            bytes = Array(bytes.prefix(random.below(bytes.count)))
        case .extend:
            bytes += (0..<(1 + random.below(64))).map { _ in random.byte() }
        case .duplicateRun:
            let start = random.below(bytes.count)
            let length = 1 + random.below(min(64, bytes.count - start))
            bytes.insert(contentsOf: bytes[start..<start + length], at: start)
        case .deleteRun:
            let start = random.below(bytes.count)
            let length = 1 + random.below(min(64, bytes.count - start))
            bytes.removeSubrange(start..<start + length)
        case .overwriteField:
            // Rewrite a whole four-byte, big-endian-looking field. Chunk
            // lengths, dimensions and offsets all have this shape, and a single
            // byte flip rarely moves them somewhere interesting.
            guard bytes.count >= 4 else { break }
            let index = random.below(bytes.count - 3)
            let replacement = random.next()
            for offset in 0..<4 {
                bytes[index + offset] = UInt8(truncatingIfNeeded: replacement >> (8 * UInt64(offset)))
            }
        }
        return bytes
    }

    /// Picks a kind and applies it, consuming the generator the same way the
    /// original test suites did, so recorded seeds keep their meaning.
    public static func random(_ bytes: [UInt8], using random: inout FuzzRandom) -> [UInt8] {
        let mutation = allCases[random.below(allCases.count)]
        return mutation.apply(to: bytes, using: &random)
    }
}
