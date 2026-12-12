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
/// missing end-of-input checks, field overwrites point a reader off the end
/// of its buffer, and boundary values find arithmetic that is correct for
/// every value an encoder writes but not for every value the field can hold.
public enum FuzzMutation: CaseIterable, Sendable {
    case bitFlips
    case byteWrites
    case truncate
    case extend
    case duplicateRun
    case deleteRun
    case overwriteField
    case interestingValue
    case numericText

    /// Integers at the edges of 8-, 16-, 32- and 64-bit ranges, signed and
    /// unsigned. A random overwrite lands near one of these about never,
    /// which is why `offset + size` overflows and `Int(UInt32)` conversions
    /// survive random fuzzing.
    static let interestingIntegers: [UInt64] = [
        0, 1, 0x7F, 0x80, 0xFF, 0x100,
        0x7FFF, 0x8000, 0xFFFF, 0x1_0000,
        0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 0xFFFF_FFFE, 0x1_0000_0000,
        0x7FFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, 0xFFFF_FFFF_FFFF_FFFF,
    ]

    /// Number spellings at the edges of what text parsers convert: beyond
    /// `Int`, beyond `Double`, non-finite, malformed, and SVG units.
    static let interestingNumbers: [String] = [
        "0", "-0", "-1", "1e30", "1e308", "1e309", "-1e309", "1e-320", "1e400",
        "NaN", "nan", "Infinity", "-Infinity", "inf",
        "2147483648", "4294967295", "4294967296",
        "9223372036854775807", "9223372036854775808", "18446744073709551616",
        "99999999999999999999999", "0.000000000000000000001",
        ".", "-", "+", "e", "1e", "1.2.3", "--1", "1e30px", "100%", "1e30%",
    ]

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
        case .interestingValue:
            // A boundary integer, in a field width and byte order the format
            // might use, or a maximal variable-length integer: eight or nine
            // continuation bytes is how a LEB128 size reaches Int.max.
            if random.chance(oneIn: 6) {
                let continuation = [UInt8](repeating: 0xFF, count: random.chance(oneIn: 2) ? 8 : 9) + [0x7F]
                let index = random.below(bytes.count)
                let end = min(bytes.count, index + continuation.count)
                bytes.replaceSubrange(index..<end, with: continuation.prefix(end - index))
                break
            }
            let widths = [1, 2, 4, 8]
            let width = widths[random.below(widths.count)]
            guard bytes.count >= width else { break }
            var value = Self.interestingIntegers[random.below(Self.interestingIntegers.count)]
            // Half the time nudge off the boundary by one, so both sides of
            // every comparison get visited.
            if random.chance(oneIn: 2) {
                value = random.chance(oneIn: 2) ? value &+ 1 : value &- 1
            }
            let index = random.below(bytes.count - width + 1)
            let bigEndian = random.chance(oneIn: 2)
            for offset in 0..<width {
                let shift = UInt64(8 * (bigEndian ? width - 1 - offset : offset))
                bytes[index + offset] = UInt8(truncatingIfNeeded: value >> shift)
            }
        case .numericText:
            // Replace a run of ASCII digits — an SVG attribute, a Netpbm
            // header field, an XML entity number — with a boundary spelling.
            // Inserted at a random position when the input has no digits.
            let replacement = Array(Self.interestingNumbers[random.below(Self.interestingNumbers.count)].utf8)
            var runs: [Range<Int>] = []
            var start: Int?
            for (index, byte) in bytes.enumerated() {
                let isDigit = byte >= 0x30 && byte <= 0x39
                if isDigit, start == nil {
                    start = index
                } else if !isDigit, let runStart = start {
                    runs.append(runStart..<index)
                    start = nil
                }
            }
            if let runStart = start {
                runs.append(runStart..<bytes.count)
            }
            if runs.isEmpty {
                bytes.insert(contentsOf: replacement, at: random.below(bytes.count + 1))
            } else {
                bytes.replaceSubrange(runs[random.below(runs.count)], with: replacement)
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
