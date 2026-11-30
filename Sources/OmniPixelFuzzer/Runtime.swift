import Foundation
import OmniPixelFuzzing

/// Timestamped lines to standard output and, once attached, to the state
/// directory's `fuzzer.log`, so an unattended session leaves a readable
/// account behind even after the terminal is gone.
final class Log: @unchecked Sendable {
    static let shared = Log()

    private let lock = NSLock()
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
    private var handle: FileHandle?

    /// Lines from a worker are indented, so they nest under the supervisor's.
    var indent = ""

    /// Opened in append mode: the supervisor and its worker write the same
    /// file from two processes, and `O_APPEND` keeps their lines whole.
    func attach(to url: URL) {
        lock.lock()
        defer { lock.unlock() }
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func callAsFunction(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "\(formatter.string(from: Date())) \(indent)\(message)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
        handle?.write(Data(line.utf8))
    }

    /// Standard error only: usage mistakes and warnings that should not go
    /// into the session log.
    func warn(_ message: String) {
        FileHandle.standardError.write(Data("OmniPixelFuzzer: \(message)\n".utf8))
    }
}

/// A flag the signal handlers raise and the working threads poll between
/// cases. Also remembers the child a supervisor is waiting on, so a handler
/// can pass the signal along.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    private var signals = 0
    private var child: pid_t = 0

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return raised
    }

    /// Raises the flag; returns how many times it has been raised, so a
    /// second Ctrl-C can escalate.
    @discardableResult
    func raise() -> Int {
        lock.lock()
        defer { lock.unlock() }
        raised = true
        signals += 1
        return signals
    }

    var childProcess: pid_t {
        get {
            lock.lock()
            defer { lock.unlock() }
            return child
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            child = newValue
        }
    }
}

enum Signals {
    /// Routes SIGINT and SIGTERM to `handler` on a private queue instead of
    /// killing the process. The returned sources must stay alive.
    static func onStop(_ handler: @escaping @Sendable (Int32) -> Void) -> [DispatchSourceSignal] {
        let queue = DispatchQueue(label: "OmniPixelFuzzer.signals")
        return [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { handler(number) }
            source.resume()
            return source
        }
    }

    static func name(_ number: Int32) -> String {
        switch number {
        case SIGILL: "SIGILL"
        case SIGTRAP: "SIGTRAP"
        case SIGABRT: "SIGABRT"
        case SIGBUS: "SIGBUS"
        case SIGSEGV: "SIGSEGV"
        case SIGFPE: "SIGFPE"
        case SIGKILL: "SIGKILL"
        case SIGINT: "SIGINT"
        case SIGTERM: "SIGTERM"
        default: "signal \(number)"
        }
    }
}

/// Seconds of machine uptime that do not advance while the machine sleeps.
/// Used for anything that judges whether a process is making progress, since
/// a Mac that slept for an hour mid-session has not hung.
func monotonicSeconds() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
}

/// Runs `body` on a thread with the stack size the fuzzing shards use and
/// waits for it, so a replayed case sees the same stack as the shard that
/// recorded it.
func onDecodeThread<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        box.value = body()
        done.signal()
    }
    thread.stackSize = FuzzMachine.decodeThreadStackSize
    thread.start()
    done.wait()
    return box.value!
}

/// The slot `onDecodeThread` passes its result through; written before the
/// semaphore is signalled and read after it is waited on.
private final class ResultBox<Value>: @unchecked Sendable {
    var value: Value?
}
