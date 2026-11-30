import Foundation
import Testing
import OmniPixel
import OmniPixelFuzzing

/// Feeds hostile inputs to every decoder: corrupted files of every format the
/// library writes, corrupted prefixes of the sample files for the formats it
/// only reads, bytes with no structure at all, and PNGs whose container is
/// intact but whose contents are not. The targets themselves are defined in
/// `FuzzTarget`, shared with the OmniPixelFuzzer executable.
///
/// The library's contract is to reject bad data by throwing, so a trap — an
/// array bounds check, an arithmetic overflow, a failed precondition — takes the
/// test process down and shows up as a crashed run rather than a failed
/// expectation. That is the point: much of the decoding hot path works through
/// raw pointers, where the compiler cannot check the arithmetic for us.
@Suite("FuzzDecoders", .tags(.fuzz),
       .enabled(if: FuzzGate.isEnabled, Comment(rawValue: FuzzGate.skipReason)),
       .timeLimit(.minutes(FuzzBudget.timeLimitMinutes)))
struct DecoderFuzzTests {

    @Test("every format with an encoder, and the sample files, have a target")
    func everyTargetIsPresent() {
        for format in FuzzTarget.encodableFormats {
            #expect(FuzzTarget.named("\(format.rawValue)-mutation") != nil,
                    "no encoder produced a seed file for \(format)")
        }
        #expect(FuzzTarget.named("sample-mutation") != nil, "no sample files found next to the package")
        #expect(FuzzTarget.named("png-deflate-stream") != nil, "the PNG encoder produced no seed files")
    }

    @Test("hostile inputs are rejected, not fatal",
          arguments: FuzzTarget.all, 0..<FuzzBudget.shardCount)
    func hostileInputsNeverCrash(target: FuzzTarget, shard: Int) {
        let oracle = FuzzOracle.recording(target: target, shard: shard)
        let total = target.iterations(of: FuzzBudget.iterations)
        var decoded = 0
        for iteration in FuzzBudget.indices(shard: shard, of: total) {
            let seed = target.seed(base: FuzzBudget.seed, iteration: iteration)
            if oracle.expect(target.input(seed: seed), seed: seed, target: target, iteration: iteration) {
                decoded += 1
            }
        }
        // Not a correctness requirement, but a run where nothing ever decoded
        // would mean the mutations are too destructive to be testing much.
        // A shard with only a handful of cases can legitimately land on all
        // rejects, so the check only applies to a real budget.
        if target.expectsDecodes, total / FuzzBudget.shardCount >= 500 {
            #expect(decoded > 0, "\(target.label): no case decoded, so little was exercised")
        }
    }
}
