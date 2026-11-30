import Foundation
import OmniPixelFuzzing

struct UsageError: Error, CustomStringConvertible {
    let description: String
}

enum Command: Equatable {
    /// Supervise worker processes until the deadline or a signal. The default.
    case run
    /// One worker process: the decoding threads. Spawned by `run`.
    case work
    /// Decode recorded case files and report, one process per invocation.
    case replay([String])
    /// Print what the saved state says has been covered and found.
    case status
    case help
}

struct Options {
    var command: Command = .run

    /// Where the cursor, the findings and the log live between sessions.
    var stateDirectory = FuzzPaths.repositoryRoot.appendingPathComponent(".fuzz", isDirectory: true)

    /// How long to fuzz; nil means until stopped.
    var duration: TimeInterval?

    /// An absolute deadline, how the supervisor hands `duration` to a worker.
    var until: Date?

    var shards = FuzzMachine.defaultShardCount

    /// Target names to run; nil means all of them.
    var targets: [String]?

    /// Seconds a shard may spend on one case before it is taken as stuck.
    var stallSeconds = 120.0

    /// Seconds between progress lines.
    var reportSeconds = 60.0

    /// Base seed for a *new* state; an existing state keeps its own.
    var seed: UInt64?

    /// Self-test hooks: trap, or never return, at this case, to exercise the
    /// crash and hang paths end to end without a real bug.
    var injectCrash: (target: String, iteration: Int)?
    var injectHang: (target: String, iteration: Int)?
    /// Never returns in the worker only; the replay decodes it normally, so
    /// it must end up filed as slow rather than as a hang.
    var injectSlow: (target: String, iteration: Int)?

    var deadline: Date? {
        until ?? duration.map { Date().addingTimeInterval($0) }
    }

    var stateURL: URL { stateDirectory.appendingPathComponent("state.json") }
    var runsDirectory: URL { stateDirectory.appendingPathComponent("runs", isDirectory: true) }
    var findingsDirectory: URL { stateDirectory.appendingPathComponent("findings", isDirectory: true) }
    var logURL: URL { stateDirectory.appendingPathComponent("fuzzer.log") }

    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var positional: [String] = []
        var iterator = arguments.makeIterator()

        func value(for option: String) throws -> String {
            guard let next = iterator.next() else {
                throw UsageError(description: "\(option) needs a value")
            }
            return next
        }
        func number<T: LosslessStringConvertible>(for option: String, _: T.Type = T.self) throws -> T {
            let text = try value(for: option)
            guard let parsed = T(text) else {
                throw UsageError(description: "\(option): \"\(text)\" is not a number")
            }
            return parsed
        }

        while let argument = iterator.next() {
            switch argument {
            case "--help", "-h":
                options.command = .help
                return options
            case "--state":
                options.stateDirectory = URL(fileURLWithPath: try value(for: argument), isDirectory: true)
            case "--hours":
                options.duration = try number(for: argument, Double.self) * 3600
            case "--minutes":
                options.duration = try number(for: argument, Double.self) * 60
            case "--until":
                options.until = Date(timeIntervalSince1970: try number(for: argument, Double.self))
            case "--shards":
                options.shards = max(1, try number(for: argument, Int.self))
            case "--targets":
                options.targets = try value(for: argument)
                    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "--stall":
                options.stallSeconds = max(1, try number(for: argument, Double.self))
            case "--report":
                options.reportSeconds = max(1, try number(for: argument, Double.self))
            case "--seed":
                options.seed = try number(for: argument, UInt64.self)
            case "--inject-crash", "--inject-hang", "--inject-slow":
                let text = try value(for: argument)
                let parts = text.split(separator: ":")
                guard parts.count == 2, let iteration = Int(parts[1]) else {
                    throw UsageError(description: "\(argument) expects target:iteration, got \"\(text)\"")
                }
                switch argument {
                case "--inject-crash": options.injectCrash = (String(parts[0]), iteration)
                case "--inject-hang": options.injectHang = (String(parts[0]), iteration)
                default: options.injectSlow = (String(parts[0]), iteration)
                }
            default:
                if argument.hasPrefix("-") {
                    throw UsageError(description: "unknown option \(argument)")
                }
                positional.append(argument)
            }
        }

        if positional.first == "replay" {
            let files = Array(positional.dropFirst())
            guard !files.isEmpty else {
                throw UsageError(description: "replay needs at least one case file or directory")
            }
            options.command = .replay(files)
            return options
        }
        guard positional.count <= 1 else {
            throw UsageError(description: "unexpected argument \"\(positional[1])\"")
        }
        switch positional.first {
        case nil, "run": options.command = .run
        case "work": options.command = .work
        case "status": options.command = .status
        case "help": options.command = .help
        case let other?: throw UsageError(description: "unknown command \"\(other)\"")
        }
        return options
    }

    /// The targets this invocation runs, validated against the known names.
    func selectedTargets() throws -> [FuzzTarget] {
        guard let names = targets else { return FuzzTarget.all }
        return try names.map { name in
            guard let target = FuzzTarget.named(name) else {
                throw UsageError(description: "unknown target \"\(name)\"; known targets: "
                    + FuzzTarget.all.map(\.name).joined(separator: ", "))
            }
            return target
        }
    }

    static let usage = """
        usage: swift run -c release OmniPixelFuzzer [run] [options]
               swift run -c release OmniPixelFuzzer status [--state DIR]
               swift run -c release OmniPixelFuzzer replay FILE|DIR...

        Feeds hostile inputs to every OmniPixel decoder until stopped, keeping its
        place between sessions: start it whenever the machine is idle, stop it with
        Ctrl-C, and the next start carries on where it left off. A decoder that
        traps or hangs is identified, filed under the state directory's findings/,
        and skipped from then on, so one bug does not end the night.

        options:
          --hours H, --minutes M   stop after this long (default: run until Ctrl-C)
          --state DIR              state directory (default: <repository>/.fuzz)
          --shards N               decoding threads (default: one per core)
          --targets a,b,...        only these targets (default: all; see list below)
          --stall SECONDS          one case taking this long counts as a hang (120)
          --report SECONDS         seconds between progress lines (60)
          --seed N                 base seed for a new state directory

        targets:
          \(FuzzTarget.all.map(\.name).joined(separator: "\n  "))

        Build with -c release: an unoptimized build decodes about ten times slower,
        and the only thing this tool produces is coverage per hour.
        """
}
