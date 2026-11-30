import Foundation

/// Facts about the build and the machine that both the test suites and the
/// fuzzer executable size their work by.
public enum FuzzMachine {

    /// Whether this module — and therefore, since SwiftPM builds a package in
    /// one configuration, the OmniPixel library — was compiled with
    /// optimization. Debug builds decode roughly an order of magnitude slower,
    /// which matters for a tool whose only output is the number of cases it
    /// got through.
    public static let isOptimizedBuild: Bool = {
        #if DEBUG
        return false
        #else
        return true
        #endif
    }()

    /// How many decoding threads saturate the machine.
    ///
    /// One per core in an optimized build. Full width is only worth it there:
    /// unoptimized code retains and releases the shared static tables — the
    /// corpus, the CRC table, the codecs' own lookup tables — on every access,
    /// and twenty threads bouncing those reference counts between caches spend
    /// more time contending than decoding (measured: barely faster than one
    /// thread, at 20× the CPU).
    public static var defaultShardCount: Int {
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        return isOptimizedBuild ? cores : min(2, cores)
    }

    /// Stack size for threads that run a decode, in bytes.
    ///
    /// The default for a secondary thread on Apple platforms, and so the stack
    /// an application's background queue would give the decoder. The fuzzer
    /// and the replay command both use it, so a recursion that overflows in a
    /// fuzzing shard overflows the same way when the case is replayed.
    public static let decodeThreadStackSize = 512 << 10
}
