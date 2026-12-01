import Foundation
import OmniPixel
import OmniPixelFuzzing

/// Hands batches of iterations to the shards and keeps the saved cursor
/// honest: a target's cursor only advances past a batch once every batch
/// before it has completed, so a session can stop at any moment and the next
/// one re-runs at most a few batches.
///
/// Targets are served by wall time, in proportion to their `timeShare`: the
/// next batch goes to whichever target has had the least time for its share.
/// Sharing by case count instead lets one expensive target — a sample
/// mutation costs thousands of BMP cases — take the whole night, and puts
/// every shard inside it at once, which is also how thirty near-cap rasters
/// come to be alive together. Time in flight is charged provisionally at the
/// target's running average and corrected when the batch completes.
final class Dispenser: @unchecked Sendable {
    struct Batch {
        let target: FuzzTarget
        let range: Range<Int>
        /// Iterations in `range` known to be fatal.
        let skipped: Set<Int>
        /// Seconds charged to the target when the batch was handed out.
        let estimatedSeconds: Double
    }

    struct Tally {
        var cases = 0
        var decoded = 0
        var violations = 0
    }

    /// Batches aim at about this long, so a shard stops promptly when asked
    /// and the cursor loses little when a session ends mid-batch.
    static let targetBatchSeconds = 1.0
    static let batchSizeRange = 16...128
    static let saveInterval = 5.0

    let seed: UInt64
    private let lock = NSLock()
    private let stateURL: URL
    private let targets: [FuzzTarget]
    private let skipped: [String: Set<Int>]
    private var state: FuzzerState
    private var dispensed: [String: Int]
    private var inProgress: [String: Set<Int>] = [:]
    /// Seconds charged to each target this session, provisional and actual.
    private var charged: [String: Double] = [:]
    /// Running average seconds per case, per target; nil until measured.
    private var secondsPerCase: [String: Double] = [:]
    private var session = Tally()
    private let sessionStarted = monotonicSeconds()
    private let secondsBefore: Double
    private var lastSave = monotonicSeconds()

    init(state: FuzzerState, targets: [FuzzTarget], stateURL: URL) {
        self.state = state
        self.targets = targets
        self.stateURL = stateURL
        seed = state.seed
        secondsBefore = state.secondsFuzzed
        skipped = state.skipped.mapValues(Set.init)
        dispensed = Dictionary(uniqueKeysWithValues: targets.map { ($0.name, state.cursors[$0.name] ?? 0) })
    }

    /// The next batch of the target that has had the least time for its share.
    func next() -> Batch? {
        lock.lock()
        defer { lock.unlock() }
        guard let target = targets.min(by: { lag($0) < lag($1) }) else { return nil }
        let size = batchSize(for: target)
        let estimate = (secondsPerCase[target.name] ?? 0) * Double(size)
        charged[target.name, default: 0] += estimate
        let start = dispensed[target.name] ?? 0
        dispensed[target.name] = start + size
        inProgress[target.name, default: []].insert(start)
        return Batch(target: target, range: start..<start + size,
                     skipped: skipped[target.name] ?? [], estimatedSeconds: estimate)
    }

    private func lag(_ target: FuzzTarget) -> Double {
        (charged[target.name] ?? 0) / target.timeShare
    }

    /// Enough cases for about a second at the target's measured pace; the
    /// full size until it has been measured.
    private func batchSize(for target: FuzzTarget) -> Int {
        guard let perCase = secondsPerCase[target.name], perCase > 0 else { return Self.batchSizeRange.upperBound }
        return min(max(Int(Self.targetBatchSeconds / perCase), Self.batchSizeRange.lowerBound),
                   Self.batchSizeRange.upperBound)
    }

    /// Every case in the batch ran.
    func complete(_ batch: Batch, _ tally: Tally, seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        inProgress[batch.target.name]?.remove(batch.range.lowerBound)
        account(batch, tally, seconds: seconds)
        if monotonicSeconds() - lastSave >= Self.saveInterval {
            saveLocked()
        }
    }

    /// The shard stopped part-way. The batch stays in progress, so the saved
    /// cursor cannot pass it and the next session runs it again.
    func abandon(_ batch: Batch, _ tally: Tally, seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        account(batch, tally, seconds: seconds)
    }

    private func account(_ batch: Batch, _ tally: Tally, seconds: Double) {
        let name = batch.target.name
        charged[name, default: 0] += seconds - batch.estimatedSeconds
        if tally.cases > 0 {
            let measured = seconds / Double(tally.cases)
            // A moving average, so one slow case does not shrink every later
            // batch to the minimum for the rest of the session.
            secondsPerCase[name] = secondsPerCase[name].map { $0 * 0.8 + measured * 0.2 } ?? measured
        }
        var totals = state.totals[name] ?? .init()
        totals.cases += tally.cases
        totals.decoded += tally.decoded
        totals.violations += tally.violations
        totals.seconds += seconds
        state.totals[name] = totals
        session.cases += tally.cases
        session.decoded += tally.decoded
        session.violations += tally.violations
    }

    func save() {
        lock.lock()
        defer { lock.unlock() }
        saveLocked()
    }

    private func saveLocked() {
        for target in targets {
            state.cursors[target.name] = inProgress[target.name]?.min() ?? dispensed[target.name] ?? 0
        }
        state.lastRun = Date()
        state.secondsFuzzed = secondsBefore + (monotonicSeconds() - sessionStarted)
        do {
            try state.save(to: stateURL)
        } catch {
            Log.shared.warn("could not save \(stateURL.path): \(error)")
        }
        lastSave = monotonicSeconds()
    }

    /// One line for the log: this worker's cases, rate and decode ratio.
    func progressLine() -> String {
        lock.lock()
        defer { lock.unlock() }
        let elapsed = monotonicSeconds() - sessionStarted
        let rate = elapsed > 0 ? Int(Double(session.cases) / elapsed) : 0
        let decoded = session.cases > 0 ? 100 * Double(session.decoded) / Double(session.cases) : 0
        return "\(Status.duration(elapsed)): \(Status.grouped(session.cases)) cases (\(Status.grouped(rate))/s), "
            + String(format: "%.1f%% decoded", decoded)
            + (session.violations > 0 ? ", \(session.violations) VIOLATIONS" : "")
    }

    /// The resume points, for the start-of-worker line.
    func cursorSummary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return targets.map { "\($0.name) \(Status.grouped(dispensed[$0.name] ?? 0))" }.joined(separator: ", ")
    }
}

/// One decoding thread: takes batches until told to stop, leaving each case
/// on disk before decoding it.
struct Shard: Sendable {
    let index: Int
    let dispenser: Dispenser
    let stop: StopFlag
    let deadline: Date?
    let run: FuzzRunDirectory?
    let findings: Findings
    let injectCrash: (target: String, iteration: Int)?
    let injectHang: (target: String, iteration: Int)?
    let injectSlow: (target: String, iteration: Int)?

    func main() {
        let recorder = run.flatMap {
            FuzzRecorder(run: $0, fileName: "shard\(index).case", fields: [("shard", String(index))])
        }
        while !stop.isSet, !(deadline.map { Date() >= $0 } ?? false), let batch = dispenser.next() {
            let oracle = FuzzOracle(label: batch.target.label, recorder: recorder)
            let started = monotonicSeconds()
            var tally = Dispenser.Tally()
            var completed = true
            for iteration in batch.range {
                if stop.isSet {
                    completed = false
                    break
                }
                if batch.skipped.contains(iteration) { continue }
                let seed = batch.target.seed(base: dispenser.seed, iteration: iteration)
                let bytes = batch.target.input(seed: seed)
                switch oracle.check(bytes, seed: seed, target: batch.target, iteration: iteration) {
                case .decoded:
                    tally.decoded += 1
                case .rejected:
                    break
                case .violation(let message):
                    tally.violations += 1
                    let filed = findings.fileViolation(
                        target: batch.target, iteration: iteration, seed: seed, bytes: bytes, message: message)
                    Log.shared("VIOLATION in \(batch.target.label), iteration \(iteration): \(message) → \(filed.path)")
                }
                tally.cases += 1
                // After the check, so the in-flight record holds this very
                // case, exactly as a trap inside the decoder would leave it.
                if let injectCrash, injectCrash.target == batch.target.name, injectCrash.iteration == iteration {
                    fatalError("injected crash (self-test) at \(batch.target.name) iteration \(iteration)")
                }
                if let injectHang, injectHang.target == batch.target.name, injectHang.iteration == iteration {
                    while true { Thread.sleep(forTimeInterval: 60) }
                }
                if let injectSlow, injectSlow.target == batch.target.name, injectSlow.iteration == iteration {
                    while true { Thread.sleep(forTimeInterval: 60) }
                }
            }
            let seconds = monotonicSeconds() - started
            if completed {
                dispenser.complete(batch, tally, seconds: seconds)
            } else {
                dispenser.abandon(batch, tally, seconds: seconds)
            }
        }
    }
}

/// `work`: the process that actually decodes. Spawned by the supervisor so
/// that a trap takes down only this process, but runnable on its own.
final class Worker {
    let options: Options

    init(options: Options) {
        self.options = options
    }

    func run() throws -> Int32 {
        let log = Log.shared
        log.indent = "  "
        try FileManager.default.createDirectory(at: options.runsDirectory, withIntermediateDirectories: true)
        let findings = Findings(directory: options.findingsDirectory)
        try findings.prepare()
        log.attach(to: options.logURL)
        if !FuzzMachine.isOptimizedBuild {
            log("WARNING: unoptimized build; expect a tenth of the throughput. Build with -c release.")
        }

        let state = try FuzzerState.loadOrCreate(at: options.stateURL, seed: options.seed)
        let targets = try options.selectedTargets()
        guard !targets.isEmpty else { throw UsageError(description: "no targets to run") }
        let dispenser = Dispenser(state: state, targets: targets, stateURL: options.stateURL)
        let run = FuzzRunDirectory(under: options.runsDirectory)

        let stop = StopFlag()
        let sources = Signals.onStop { number in
            if stop.raise() == 1 {
                log("\(Signals.name(number)): finishing the cases in flight")
            }
        }
        defer { _ = sources }

        let deadline = options.deadline
        log("worker \(ProcessInfo.processInfo.processIdentifier): \(options.shards) shards, "
            + "\(targets.count) targets"
            + (deadline.map { ", until \(Status.timestamp($0))" } ?? "")
            + "; resuming at \(dispenser.cursorSummary())")

        let group = DispatchGroup()
        for index in 0..<options.shards {
            let shard = Shard(index: index, dispenser: dispenser, stop: stop, deadline: deadline,
                              run: run, findings: findings,
                              injectCrash: options.injectCrash, injectHang: options.injectHang,
                              injectSlow: options.injectSlow)
            group.enter()
            let thread = Thread {
                shard.main()
                group.leave()
            }
            thread.name = "fuzz-shard-\(index)"
            thread.stackSize = FuzzMachine.decodeThreadStackSize
            thread.start()
        }

        let timers = DispatchQueue(label: "OmniPixelFuzzer.timers")
        let reporter = DispatchSource.makeTimerSource(queue: timers)
        reporter.schedule(deadline: .now() + options.reportSeconds, repeating: options.reportSeconds)
        reporter.setEventHandler { log(dispenser.progressLine()) }
        reporter.resume()

        // A worker outlives its supervisor only by accident — Xcode's Stop
        // button sends the supervisor SIGKILL, which it cannot forward — and
        // an orphan would fuzz on with no deadline and nobody to triage for
        // it. Being re-parented is the signal; stopping is the same clean
        // stop a signal would cause.
        let parent = getppid()
        let orphanWatch = DispatchSource.makeTimerSource(queue: timers)
        orphanWatch.schedule(deadline: .now() + 1, repeating: 1)
        orphanWatch.setEventHandler {
            if getppid() != parent, stop.raise() == 1 {
                log("the supervisor is gone; stopping after the cases in flight")
            }
        }
        orphanWatch.resume()

        group.wait()
        reporter.cancel()
        orphanWatch.cancel()
        dispenser.save()
        log("worker done: \(dispenser.progressLine())")
        return 0
    }
}
