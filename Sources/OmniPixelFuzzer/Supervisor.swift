import Foundation
import OmniPixelFuzzing

/// `run`: keeps a worker going until the deadline or a signal.
///
/// The decoding happens in a child process because the failures being hunted
/// are traps and hangs, which end or wedge whatever process they happen in.
/// When the worker dies, the cases its shards had in flight are replayed one
/// per process: the one that crashes again is filed as a finding and skipped
/// from then on, the rest are cleared, and a fresh worker carries on. A shard
/// that stops making progress is caught the same way, by killing the worker
/// and letting the replay time out.
final class Supervisor {
    /// After this many findings in one target during a session the target
    /// is left out until the next start: one systematic bug should not eat
    /// the night in restart cycles.
    static let findingsPerTargetLimit = 20

    let options: Options
    private let log = Log.shared
    private let stop = StopFlag()
    private let findings: Findings
    private var sessionFindings: [String: Int] = [:]
    private var excluded: Set<String> = []

    /// Consecutive worker deaths, each within a minute of starting, that no
    /// suspect explained. That pattern means something fails before or
    /// outside any one case, and restarting will not help.
    private var unexplainedQuickDeaths = 0
    private var workerStarted = monotonicSeconds()

    init(options: Options) {
        self.options = options
        findings = Findings(directory: options.findingsDirectory)
    }

    static let executable: URL = Bundle.main.executableURL
        ?? URL(fileURLWithPath: CommandLine.arguments[0])

    /// The self-test hooks, passed to every child so an injected fault
    /// behaves like a real one in the worker and in the replay alike.
    private var injectionArguments: [String] {
        var arguments: [String] = []
        if let inject = options.injectCrash {
            arguments += ["--inject-crash", "\(inject.target):\(inject.iteration)"]
        }
        if let inject = options.injectHang {
            arguments += ["--inject-hang", "\(inject.target):\(inject.iteration)"]
        }
        if let inject = options.injectSlow {
            arguments += ["--inject-slow", "\(inject.target):\(inject.iteration)"]
        }
        return arguments
    }

    func run() throws -> Int32 {
        try FileManager.default.createDirectory(at: options.runsDirectory, withIntermediateDirectories: true)
        try findings.prepare()
        log.attach(to: options.logURL)
        let targets = try options.selectedTargets()
        var state = try FuzzerState.loadOrCreate(at: options.stateURL, seed: options.seed)
        state.sessions += 1
        try state.save(to: options.stateURL)

        if !FuzzMachine.isOptimizedBuild {
            log("WARNING: unoptimized build; expect a tenth of the throughput. Build with -c release.")
        }
        let deadline = options.deadline
        log("session \(state.sessions): \(targets.count) targets, \(options.shards) shards, seed \(state.seed)"
            + (deadline.map { ", until \(Status.timestamp($0))" } ?? ", until stopped")
            + "; state in \(options.stateDirectory.path)")

        let sources = Signals.onStop { [stop, log] number in
            let child = stop.childProcess
            if stop.raise() == 1 {
                log("\(Signals.name(number)): stopping after the cases in flight (send again to force)")
                if child > 0 { kill(child, SIGTERM) }
            } else {
                log("forced stop")
                if child > 0 { kill(child, SIGKILL) }
                exit(130)
            }
        }
        defer { _ = sources }

        var pendingStall: Stall?
        session: while true {
            let culpritFound = try triage(stall: pendingStall)
            pendingStall = nil
            if culpritFound {
                unexplainedQuickDeaths = 0
            }
            if unexplainedQuickDeaths >= 3 {
                log("three workers in a row died within a minute of starting and no case reproduced it alone; "
                    + "giving up — see findings/unconfirmed and the log")
                return 1
            }
            if stop.isSet {
                log("stopped")
                break
            }
            if let deadline, Date() >= deadline {
                log("time is up")
                break
            }
            let active = targets.filter { !excluded.contains($0.name) }
            if active.isEmpty {
                log("every target has reached \(Self.findingsPerTargetLimit) findings this session; stopping")
                break
            }

            workerStarted = monotonicSeconds()
            switch try runWorker(targets: active, deadline: deadline) {
            case .finished(0):
                break session
            case .finished(let status):
                log("worker exited with status \(status); stopping")
                return status
            case .died(let number):
                log("worker died with \(Signals.name(number)); its in-flight cases will be replayed")
            case .stalled(let file, let header):
                pendingStall = Stall(file: file, header: header)
            }
        }

        if let final = try? FuzzerState.load(from: options.stateURL) {
            log("summary:\n" + Status.report(final, options: options))
        }
        return 0
    }

    // MARK: Worker

    enum WorkerOutcome {
        case finished(Int32)
        case died(Int32)
        /// The in-flight file that stopped changing, and its header as last
        /// seen, so triage can tell whether the file still holds that case.
        case stalled(file: URL, header: Data)
    }

    /// What a stall left for triage to attribute.
    struct Stall {
        let file: URL
        let header: Data
    }

    private func runWorker(targets: [FuzzTarget], deadline: Date?) throws -> WorkerOutcome {
        let process = Process()
        process.executableURL = Self.executable
        var arguments = [
            "work",
            "--state", options.stateDirectory.path,
            "--shards", String(options.shards),
            "--report", String(options.reportSeconds),
            "--targets", targets.map(\.name).joined(separator: ","),
        ]
        if let deadline {
            arguments += ["--until", String(deadline.timeIntervalSince1970)]
        }
        process.arguments = arguments + injectionArguments
        try process.run()
        let pid = process.processIdentifier
        stop.childProcess = pid
        defer { stop.childProcess = 0 }

        var watch = StallWatch(threshold: options.stallSeconds, runsDirectory: options.runsDirectory)
        while process.isRunning {
            Thread.sleep(forTimeInterval: 2)
            if let stale = watch.stalledFile(workerPID: pid) {
                log("a shard has been on one case for over \(Int(options.stallSeconds))s "
                    + "(\(stale.file.lastPathComponent)); killing the worker to replay it on its own")
                noteDeath(of: pid, reason: "killed after \(stale.file.lastPathComponent) stalled")
                kill(pid, SIGKILL)
                process.waitUntilExit()
                return .stalled(file: stale.file, header: stale.header)
            }
        }
        switch process.terminationReason {
        case .exit:
            return .finished(process.terminationStatus)
        default:
            noteDeath(of: pid, reason: "died with \(Signals.name(process.terminationStatus))")
            return .died(process.terminationStatus)
        }
    }

    /// The file whose presence tells the next triage that this supervisor saw
    /// the worker die. Leftovers in a run *without* it mean the whole tree was
    /// ended from outside — Xcode's Stop, `kill -9`, a lost power supply —
    /// which is not evidence against any case.
    static let deathMarker = "death.txt"

    private func noteDeath(of pid: pid_t, reason: String) {
        let runs = (try? FileManager.default.contentsOfDirectory(atPath: options.runsDirectory.path)) ?? []
        guard let run = runs.first(where: { $0.hasPrefix("run-") && $0.hasSuffix("-\(pid)") }) else { return }
        let marker = options.runsDirectory.appendingPathComponent(run, isDirectory: true)
            .appendingPathComponent(Self.deathMarker)
        try? Data("\(Date())\n\(reason)\n".utf8).write(to: marker)
    }

    /// Watches the worker's in-flight files. A file whose header has not
    /// changed for the threshold — the seed line changes every case — is a
    /// stuck shard. Measured in time the machine was awake, so a Mac that
    /// slept mid-session does not look like a hang. Headers rather than
    /// modification times because the worker writes through a memory map,
    /// which does not update the time reliably.
    struct StallWatch {
        let threshold: Double
        let runsDirectory: URL
        private var unchanged: [String: (header: Data, since: Double)] = [:]

        init(threshold: Double, runsDirectory: URL) {
            self.threshold = threshold
            self.runsDirectory = runsDirectory
        }

        mutating func stalledFile(workerPID: pid_t) -> Stall? {
            let fileManager = FileManager.default
            let runs = (try? fileManager.contentsOfDirectory(atPath: runsDirectory.path)) ?? []
            guard let run = runs.first(where: { $0.hasPrefix("run-") && $0.hasSuffix("-\(workerPID)") }) else {
                return nil
            }
            let inFlight = runsDirectory.appendingPathComponent(run, isDirectory: true)
                .appendingPathComponent(FuzzRunDirectory.Kind.inFlight.rawValue, isDirectory: true)
            let now = monotonicSeconds()
            for name in (try? fileManager.contentsOfDirectory(atPath: inFlight.path)) ?? [] where name.hasSuffix(".case") {
                let url = inFlight.appendingPathComponent(name)
                guard let handle = FileHandle(forReadingAtPath: url.path),
                      let header = try? handle.read(upToCount: 4096) else { continue }
                try? handle.close()
                if let seen = unchanged[name], seen.header == header {
                    if now - seen.since >= threshold { return Stall(file: url, header: header) }
                } else {
                    unchanged[name] = (header, now)
                }
            }
            return nil
        }
    }

    // MARK: Triage

    enum ReplayOutcome {
        case returned(Int32, String)
        case crashed(Int32, String)
        case hung(String)
        case interrupted
    }

    /// Replays every case left in flight by a dead worker, one process each,
    /// files what fails, and updates the skip list. Returns whether any
    /// suspect reproduced the death; if none did, the suspects are kept under
    /// `findings/unconfirmed`, since a crash that needs company — shared
    /// state, a race, an earlier case — is still a crash.
    ///
    /// After a stall the culprit is already known: the file that stopped
    /// changing. It is filed and skipped whatever its replay does, because a
    /// case that takes a second alone and minutes in company would otherwise
    /// be cleared, re-run, and stall the next worker in the same place.
    @discardableResult
    private func triage(stall: Stall? = nil) throws -> Bool {
        let suspects = FuzzRunDirectory.inFlightFiles(under: options.runsDirectory)
        guard !suspects.isEmpty else {
            FuzzRunDirectory.pruneCleanRuns(under: options.runsDirectory)
            return false
        }
        // Each suspect's run directory is two levels up (run/in-flight/file).
        func observed(_ file: URL) -> Bool {
            let marker = file.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(Self.deathMarker)
            return FileManager.default.fileExists(atPath: marker.path)
        }
        let deathObserved = suspects.contains(where: observed)
        if deathObserved {
            log("\(suspects.count) case(s) were in flight when a worker died; replaying each in its own process")
        } else {
            log("\(suspects.count) case(s) were in flight when an earlier session was ended from outside "
                + "(Xcode's Stop, kill -9, or a crash of the supervisor itself); replaying each to be sure")
        }
        var state = try FuzzerState.loadOrCreate(at: options.stateURL, seed: nil)
        defer {
            try? state.save(to: options.stateURL)
            FuzzRunDirectory.pruneCleanRuns(under: options.runsDirectory)
        }
        var culpritFound = false
        var cleared: [(file: URL, data: Data, name: String, output: String)] = []
        var stallMatched = false
        defer {
            if let stall, !stallMatched {
                log("  the stalled shard (\(stall.file.lastPathComponent)) had moved on to another case "
                    + "by the time the worker was killed; nothing to attribute the stall to")
            }
        }

        for file in suspects {
            let raw = (try? Data(contentsOf: file)) ?? Data()
            let record = try? FuzzRecord.decode(raw)
            // The stalled file still holds the stalled case unless the shard
            // finished it in the moment between detection and the kill.
            // Compared on the raw file, before trimming, since the header
            // snapshot is longer than most records.
            let isStalledCase = stall.map { $0.file.path == file.path && raw.starts(with: $0.header) } ?? false
            if isStalledCase { stallMatched = true }
            // In-flight files are preallocated; the filed copy is exact.
            let data = record.map { raw.prefix($0.length) } ?? raw
            let description = record?.summary ?? file.lastPathComponent
            let name = record.map { Findings.fileName(for: $0, fallback: file.lastPathComponent) }
                ?? file.lastPathComponent

            func skip() {
                guard let record, let target = record.target, let iteration = record.iteration else { return }
                state.skip(target: target, iteration: iteration)
                sessionFindings[target, default: 0] += 1
                if sessionFindings[target] == Self.findingsPerTargetLimit {
                    excluded.insert(target)
                    log("\(target): \(Self.findingsPerTargetLimit) findings this session; "
                        + "leaving it out until the next start")
                }
            }
            func notes(_ outcome: String, _ output: String) -> String {
                self.notes("\(outcome)\n\(description)", output)
            }

            switch replayInChild(file) {
            case .returned(0, let output) where isStalledCase:
                let alone = output.split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                let filed = findings.file(.slow, record: data, named: name,
                                          notes: notes("stalled the worker for over \(Int(options.stallSeconds))s; "
                                                       + "alone: \(alone)", output))
                log("  SLOW: \(description) stalled the worker, alone \(alone) → \(filed.path)")
                skip()
                culpritFound = true
            case .returned(0, let output):
                log("  cleared: \(description)")
                cleared.append((file, data, name, output))
                continue
            case .returned(Replay.violationStatus, let output):
                let filed = findings.file(.violations, record: data, named: name,
                                          notes: notes("contract violation", output))
                log("  VIOLATION: \(description) → \(filed.path)")
            case .returned(let status, let output):
                log("  replay exited with status \(status) for \(description): "
                    + output.trimmingCharacters(in: .whitespacesAndNewlines))
            case .crashed(let number, let output):
                let filed = findings.file(.crashes, record: data, named: name,
                                          notes: notes("crashed with \(Signals.name(number))", output))
                log("  CRASH (\(Signals.name(number))): \(description) → \(filed.path)")
                skip()
                culpritFound = true
            case .hung(let output):
                let filed = findings.file(.hangs, record: data, named: name,
                                          notes: notes("no verdict after \(Int(options.stallSeconds))s", output))
                log("  HANG: \(description) → \(filed.path)")
                skip()
                culpritFound = true
            case .interrupted:
                log("  interrupted; the remaining suspects stay in place for the next start")
                return culpritFound
            }
            try? FileManager.default.removeItem(at: file)
        }

        if !culpritFound, deathObserved {
            let stamp = Int(Date().timeIntervalSince1970)
            for suspect in cleared {
                findings.file(.unconfirmed, record: suspect.data, named: "\(stamp)-\(suspect.name)",
                              notes: notes("in flight when the worker died; decoded fine alone", suspect.output))
            }
            log("  none of the \(cleared.count) suspects reproduced the death alone; kept under "
                + "\(findings.directory(for: .unconfirmed).path)")
            if monotonicSeconds() - workerStarted < 60 {
                unexplainedQuickDeaths += 1
            } else {
                unexplainedQuickDeaths = 0
            }
        } else if !culpritFound {
            // Nothing died on its own, so there is nothing to attribute;
            // the cases were simply interrupted.
            log("  all \(cleared.count) replayed fine; discarded")
        }
        for suspect in cleared {
            try? FileManager.default.removeItem(at: suspect.file)
        }
        return culpritFound
    }

    private func notes(_ outcome: String, _ output: String) -> String {
        "\(Date())\n\(outcome)\n\n\(output)"
    }

    private func replayInChild(_ file: URL) -> ReplayOutcome {
        let process = Process()
        process.executableURL = Self.executable
        process.arguments = ["replay", file.path] + injectionArguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return .returned(1, "could not start the replay: \(error)")
        }
        stop.childProcess = process.processIdentifier
        defer { stop.childProcess = 0 }
        let output = OutputCollector(pipe.fileHandleForReading)

        let started = monotonicSeconds()
        var timedOut = false
        while process.isRunning {
            if monotonicSeconds() - started >= options.stallSeconds {
                timedOut = true
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let text = output.finish()
        if timedOut { return .hung(text) }
        switch process.terminationReason {
        case .exit:
            return .returned(process.terminationStatus, text)
        default:
            let number = process.terminationStatus
            if number == SIGINT || number == SIGTERM { return .interrupted }
            return .crashed(number, text)
        }
    }

    /// Drains a child's output on another thread, so a chatty child cannot
    /// block on a full pipe while we wait for it.
    final class OutputCollector: @unchecked Sendable {
        private var data = Data()
        private let group = DispatchGroup()

        init(_ handle: FileHandle) {
            group.enter()
            DispatchQueue.global().async {
                let collected = handle.readDataToEndOfFile()
                self.data = collected
                self.group.leave()
            }
        }

        func finish() -> String {
            group.wait()
            return String(decoding: data, as: UTF8.self)
        }
    }
}
