import Foundation
import OmniPixel

/// One family of hostile inputs: a name, and a way to produce the input for
/// any case from its seed alone.
///
/// Every case is a pure function of `(base seed, iteration)`, so a reported
/// seed replays exactly, a recorded iteration can be skipped once it is known
/// to crash, and the test suites and the fuzzer executable — which share these
/// targets — cover the same space.
public struct FuzzTarget: Sendable, CustomStringConvertible {

    /// Stable identifier, used in file names and the fuzzer's saved state.
    public let name: String

    /// Human-readable label, as it appears in failure messages and records.
    public let label: String

    /// Share of the iteration budget this target gets in the test suites.
    /// Mutating a sample file runs a full AV1 or HEVC decoder per case, orders
    /// of magnitude more than a PNG or BMP case, so it gets a tenth.
    public let budgetShare: Double

    /// Share of wall time this target gets in the fuzzer executable, which
    /// runs for hours and divides time rather than cases: by count, one
    /// expensive target takes the whole night. The sample target covers three
    /// decoders — AVIF, HEIC and SVG — and gets a share for each.
    public let timeShare: Double

    /// Whether a run in which *no* case decoded means the mutations are too
    /// destructive to be testing much. Not a correctness requirement; a
    /// sanity check on the generator.
    public let expectsDecodes: Bool

    private let multiplier: UInt64
    private let generate: @Sendable (inout FuzzRandom) -> [UInt8]

    private init(name: String, label: String, budgetShare: Double, timeShare: Double = 1,
                 expectsDecodes: Bool, multiplier: UInt64,
                 generate: @escaping @Sendable (inout FuzzRandom) -> [UInt8]) {
        self.name = name
        self.label = label
        self.budgetShare = budgetShare
        self.timeShare = timeShare
        self.expectsDecodes = expectsDecodes
        self.multiplier = multiplier
        self.generate = generate
    }

    public var description: String { name }

    /// The seed of one case. Each target has its own stride, so the same
    /// iteration of two targets does not share a random sequence.
    public func seed(base: UInt64, iteration: Int) -> UInt64 {
        base &+ UInt64(iteration) &* multiplier
    }

    /// The input for a case.
    public func input(seed: UInt64) -> [UInt8] {
        var random = FuzzRandom(seed: seed)
        return generate(&random)
    }

    /// How many of `total` iterations this target runs, at its budget share.
    public func iterations(of total: Int) -> Int {
        budgetShare >= 1 ? total : max(100, Int(Double(total) * budgetShare))
    }

    // MARK: The targets

    /// Formats the library can encode, so the corpus is generated rather than
    /// checked in. AVIF, HEIC and SVG are decode-only and covered by
    /// `sampleMutation` instead.
    public static let encodableFormats: [ImageFormat] = [.png, .jpeg, .gif, .tiff, .webp, .bmp, .qoi, .netpbm]

    /// Every target, in a fixed order. Building this encodes the corpus, so it
    /// happens once per process.
    public static let all: [FuzzTarget] = {
        var targets = encodableFormats.compactMap(mutation(of:))
        if let sample = sampleMutation() {
            targets.append(sample)
        }
        targets.append(arbitraryBytes())
        targets.append(pngRowContent())
        targets.append(pngGeometry())
        if let deflate = pngDeflateStream() {
            targets.append(deflate)
        }
        return targets
    }()

    public static func named(_ name: String) -> FuzzTarget? {
        all.first { $0.name == name }
    }

    /// Corrupted files of a format the library encodes. Nil if the encoder
    /// produced no seed files.
    static func mutation(of format: ImageFormat) -> FuzzTarget? {
        // Encoded once up front: every shard and every case shares these, and
        // encoding a PNG costs far more than decoding the corrupted result.
        let seeds = FuzzCorpus.encodedSeeds(for: format).map { [UInt8]($0) }
        guard !seeds.isEmpty else { return nil }
        return FuzzTarget(
            name: "\(format.rawValue)-mutation",
            label: "\(format) mutation",
            budgetShare: 1,
            expectsDecodes: true,
            multiplier: 0x9E37_79B9
        ) { random in
            let original = seeds[random.below(seeds.count)]
            var bytes = FuzzMutation.random(original, using: &random)
            // PNG guards every chunk with a CRC, so without repairing it most
            // mutations would never reach the decoding logic at all.
            if format == .png, random.chance(oneIn: 2) {
                bytes = PNGBuilder.repairingCRCs(bytes)
            }
            return bytes
        }
    }

    /// Corrupted prefixes of the repository's sample files, which is how the
    /// decode-only container formats — AVIF, HEIC, SVG — get covered. Nil if
    /// the checkout has no `Samples/` directory.
    static func sampleMutation() -> FuzzTarget? {
        // Whole sample files can be large; a prefix keeps each case quick
        // while still covering the container parsers.
        let samples = FuzzCorpus.sampleFiles.map { [UInt8]($0.data.prefix(8 << 10)) }
        guard !samples.isEmpty else { return nil }
        return FuzzTarget(
            name: "sample-mutation",
            label: "sample mutation",
            budgetShare: 0.1,
            timeShare: 3,
            expectsDecodes: false,
            multiplier: 0x8E37_79B1
        ) { random in
            let original = samples[random.below(samples.count)]
            return FuzzMutation.random(original, using: &random)
        }
    }

    /// Bytes with no valid structure at all: the format detector and every
    /// `canDecode` must cope with arbitrary input, including very short input.
    static func arbitraryBytes() -> FuzzTarget {
        // The first eight bytes of a valid file, one entry per distinct
        // signature: from our encoders where the library has one, from the
        // sample files for the decode-only formats.
        let prefixes: [[UInt8]] = {
            let encoded = ImageFormat.allCases.compactMap { format -> [UInt8]? in
                guard let data = try? FuzzCorpus.sampleImage(width: 2, height: 2).encoded(as: format)
                else { return nil }
                return Array([UInt8](data).prefix(8))
            }
            let sampled = FuzzCorpus.sampleFiles.map { Array($0.data.prefix(8)) }
            var seen = Set<[UInt8]>()
            return (encoded + sampled).filter { seen.insert($0).inserted }
        }()
        return FuzzTarget(
            name: "arbitrary-bytes",
            label: "arbitrary bytes",
            budgetShare: 1,
            expectsDecodes: false,
            multiplier: 0x7E37_79A7
        ) { random in
            let count = random.below(512)
            var bytes = (0..<count).map { _ in random.byte() }
            // Half the cases start with a real signature, so detection succeeds
            // and the bytes reach an actual decoder.
            if random.chance(oneIn: 2), !prefixes.isEmpty {
                bytes = prefixes[random.below(prefixes.count)] + bytes
            }
            return bytes
        }
    }

    // MARK: PNG structure

    // Mutating a whole PNG mostly produces something the CRC or the zlib
    // header rejects. These targets keep the container well-formed on purpose
    // and corrupt what is inside it, so the row unfiltering, the pixel
    // conversion and the Adam7 pass arithmetic — all of which walk raw
    // pointers — actually run.

    private static func randomLayout(using random: inout FuzzRandom) -> PNGBuilder.Layout {
        let combination = PNGBuilder.validCombinations[random.below(PNGBuilder.validCombinations.count)]
        return PNGBuilder.Layout(
            width: 1 + random.below(40),
            height: 1 + random.below(40),
            bitDepth: combination.bitDepth,
            colorType: combination.colorType,
            interlaced: random.chance(oneIn: 2)
        )
    }

    /// Arbitrary content in the unfiltered stream, including the per-row
    /// filter type bytes, and a stream that is too short or too long for the
    /// header.
    static func pngRowContent() -> FuzzTarget {
        FuzzTarget(
            name: "png-row-content",
            label: "PNG row content",
            budgetShare: 1,
            expectsDecodes: true,
            multiplier: 0x6E37_7993
        ) { random in
            let layout = randomLayout(using: &random)
            var raw = PNGBuilder.rawStream(layout, filterType: nil)

            for _ in 0..<(1 + random.below(20)) where !raw.isEmpty {
                raw[random.below(raw.count)] = random.byte()
            }
            switch random.below(4) {
            case 0: raw = Array(raw.prefix(random.below(raw.count + 1)))
            case 1: raw += (0..<(1 + random.below(64))).map { _ in random.byte() }
            default: break
            }
            return PNGBuilder.file(layout, raw: raw)
        }
    }

    /// A header that disagrees with the data it describes. This is where the
    /// pass geometry could walk off either the row buffer or the pixel buffer.
    static func pngGeometry() -> FuzzTarget {
        FuzzTarget(
            name: "png-geometry",
            label: "PNG geometry",
            budgetShare: 1,
            expectsDecodes: false,
            multiplier: 0x5E37_7981
        ) { random in
            // Build the stream for one layout and describe it as another.
            let actual = randomLayout(using: &random)
            var claimed = randomLayout(using: &random)
            // Occasionally keep the dimensions and change only the sample
            // format, which is the subtler mismatch.
            if random.chance(oneIn: 3) {
                claimed.width = actual.width
                claimed.height = actual.height
            }
            let raw = PNGBuilder.rawStream(actual, filterType: nil)
            return PNGBuilder.file(claimed, raw: raw)
        }
    }

    /// Byte noise inside a well-formed container with the CRCs repaired, so
    /// corruption lands in the zlib stream and the Huffman tables.
    ///
    /// The seeds are compressed with our own encoder, so the bytes being
    /// mutated are a real dynamic-Huffman stream rather than the stored
    /// blocks `PNGBuilder` emits. Nil if the encoder produced none.
    static func pngDeflateStream() -> FuzzTarget? {
        let seeds: [[UInt8]] = [(7, 5), (16, 16), (33, 21), (40, 40)].compactMap { width, height in
            guard let data = try? FuzzCorpus.sampleImage(width: width, height: height)
                .encoded(as: .png) else { return nil }
            return [UInt8](data)
        }
        guard !seeds.isEmpty else { return nil }
        return FuzzTarget(
            name: "png-deflate-stream",
            label: "PNG deflate stream",
            budgetShare: 1,
            expectsDecodes: false,
            multiplier: 0x4E37_7975
        ) { random in
            var bytes = seeds[random.below(seeds.count)]
            for _ in 0..<(1 + random.below(16)) where !bytes.isEmpty {
                let index = random.below(bytes.count)
                if random.chance(oneIn: 2) {
                    bytes[index] ^= UInt8(1 << random.below(8))
                } else {
                    bytes[index] = random.byte()
                }
            }
            if random.chance(oneIn: 4) {
                bytes = Array(bytes.prefix(random.below(bytes.count + 1)))
            }
            return PNGBuilder.repairingCRCs(bytes)
        }
    }
}
