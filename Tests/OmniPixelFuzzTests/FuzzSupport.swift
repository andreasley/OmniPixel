import Foundation
import Testing
import OmniPixel
import OmniPixelFuzzing

// The generators, mutations, corpus and recorder live in the OmniPixelFuzzing
// module, shared with the OmniPixelFuzzer executable. What is here is the
// Swift Testing side: when the suites run, how much they do, and how a verdict
// becomes an expectation.

extension Tag {
    /// Randomized robustness testing. Tagged so an Xcode test plan can select
    /// or exclude it as a group; see `FuzzGate` for how a run opts in.
    @Tag static var fuzz: Self
}

/// Decides whether the randomized suites run at all.
///
/// They take as long as you let them, so they stay off during an ordinary
/// `swift test`. A run opts in either by naming them on the command line —
/// `swift test --filter Fuzz` — or by setting `OMNIPIXEL_FUZZ`, which is what an
/// Xcode test plan should do, since Xcode selects tests without passing a
/// filter this process can see.
enum FuzzGate {
    static let isEnabled: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if let flag = environment["OMNIPIXEL_FUZZ"], flag != "0", !flag.isEmpty {
            return true
        }
        return filterMentions("fuzz")
    }()

    /// Whether a `--filter` value names the given word (case-insensitively).
    ///
    /// SwiftPM forwards `--filter` to the test runner, so the selection is
    /// visible here. Matching the value rather than the whole argument list
    /// matters: this bundle's own path also contains "Fuzz".
    static func filterMentions(_ word: String) -> Bool {
        var arguments = ProcessInfo.processInfo.arguments.makeIterator()
        while let argument = arguments.next() {
            let value: String?
            if argument == "--filter" {
                value = arguments.next()
            } else if argument.hasPrefix("--filter=") {
                value = String(argument.dropFirst("--filter=".count))
            } else {
                value = nil
            }
            if let value, value.range(of: word, options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }

    static let skipReason = """
        Randomized suites are off by default. Run `swift test --filter Fuzz`, or \
        set OMNIPIXEL_FUZZ=1 (for example as an Xcode test plan's environment \
        variable). OMNIPIXEL_FUZZ_ITERATIONS scales the work; \
        OMNIPIXEL_FUZZ_SEED replays a reported failure. For long sessions use \
        the OmniPixelFuzzer executable instead.
        """
}

/// How much work each randomized test does, and where its randomness starts.
enum FuzzBudget {
    /// Cases per target. The default is enough to be meaningful in a few
    /// seconds per format; raise it for a longer session.
    static let iterations = integer(named: "OMNIPIXEL_FUZZ_ITERATIONS", default: 5_000)

    /// The base seed. Every case derives its own seed from this and its index,
    /// so a reported seed replays the whole run exactly.
    static let seed = UInt64(integer(named: "OMNIPIXEL_FUZZ_SEED", default: 0x243F_6A88))

    /// Minutes any one randomized test may take.
    ///
    /// Scaled with the budget, because the work here is deliberately
    /// user-configurable: a fixed limit would fail exactly the long runs it is
    /// meant to protect, and a debug or sanitizer build is an order of magnitude
    /// slower again. Generous on purpose — this only has to notice a decoder
    /// stuck in a loop, not police throughput.
    static let timeLimitMinutes: Int = {
        if let text = ProcessInfo.processInfo.environment["OMNIPIXEL_FUZZ_MINUTES"],
           let parsed = Int(text), parsed > 0 {
            return parsed
        }
        return max(30, iterations / 100)
    }()

    /// How many parameterized shards each target splits into.
    ///
    /// Swift Testing runs test cases concurrently on a pool as wide as the
    /// machine, so one shard per core saturates it without oversubscribing —
    /// a single-threaded loop would leave the machine idle instead. The
    /// shards stride the same global iteration indices whatever this count
    /// is, so which cases a run covers, and what a reported seed means, do
    /// not depend on the machine. `OMNIPIXEL_FUZZ_SHARDS` overrides the
    /// default, which `FuzzMachine` keeps narrow in unoptimized builds.
    static let shardCount: Int = {
        if let text = ProcessInfo.processInfo.environment["OMNIPIXEL_FUZZ_SHARDS"],
           let parsed = Int(text), parsed > 0 {
            return parsed
        }
        return FuzzMachine.defaultShardCount
    }()

    /// The global iteration indices one shard covers, out of `total`.
    /// Interleaved rather than blocked, so the expensive cases spread evenly
    /// across the shards.
    static func indices(shard: Int, of total: Int) -> StrideTo<Int> {
        stride(from: shard, to: total, by: shardCount)
    }

    private static func integer(named name: String, default fallback: Int) -> Int {
        guard let text = ProcessInfo.processInfo.environment[name],
              let parsed = Int(text), parsed > 0 else {
            return fallback
        }
        return parsed
    }
}

/// Where this test process records its in-flight cases.
///
/// Defaults to `.build/fuzz/` in the repository. `OMNIPIXEL_FUZZ_RECORD=0`
/// turns recording off; any other value is used as the base directory.
enum FuzzSession {
    static let run: FuzzRunDirectory? = {
        let base: URL
        switch ProcessInfo.processInfo.environment["OMNIPIXEL_FUZZ_RECORD"] {
        case "0", "off", "no", "false":
            return nil
        case let path? where !path.isEmpty:
            base = URL(fileURLWithPath: path, isDirectory: true)
        default:
            base = FuzzPaths.repositoryRoot
                .appendingPathComponent(".build", isDirectory: true)
                .appendingPathComponent("fuzz", isDirectory: true)
        }
        guard let run = FuzzRunDirectory(under: base) else { return nil }
        FileHandle.standardError.write(Data(
            "fuzz: recording in-flight cases under \(run.url.path)\n".utf8))
        return run
    }()
}

extension FuzzOracle {
    /// An oracle for one shard of a target that leaves a trail in this
    /// process's run directory, if there is one.
    static func recording(target: FuzzTarget, shard: Int) -> FuzzOracle {
        let recorder = FuzzSession.run.flatMap { run in
            FuzzRecorder(
                run: run,
                fileName: FuzzRecorder.fileName(label: target.label, shard: shard),
                fields: [("label", target.label), ("shard", String(shard))]
            )
        }
        return FuzzOracle(label: target.label, recorder: recorder)
    }

    /// Checks the contract and turns a violation into a recorded issue.
    /// Returns whether the bytes decoded.
    @discardableResult
    func expect(_ bytes: [UInt8], seed: UInt64, target: FuzzTarget? = nil, iteration: Int? = nil) -> Bool {
        switch check(bytes, seed: seed, target: target, iteration: iteration) {
        case .decoded:
            return true
        case .rejected:
            return false
        case .violation(let message):
            Issue.record(Comment(rawValue: "\(label): \(message). Replay with OMNIPIXEL_FUZZ_SEED=\(seed)."))
            return false
        }
    }
}
