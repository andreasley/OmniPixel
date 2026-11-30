import Foundation
import OmniPixel

/// The directory one fuzzing run records into: three subdirectories, one per
/// kind of record, under a per-run directory named by time and process ID.
///
/// Runs that ended cleanly leave an empty `in-flight` directory and are
/// pruned when the next run starts; runs that died keep everything, so the
/// evidence survives any number of later clean runs.
public final class FuzzRunDirectory: Sendable {

    /// The three records a shard keeps, each in its own subdirectory.
    public enum Kind: String, CaseIterable, Sendable {
        case inFlight = "in-flight"
        case slowest
        case memory
    }

    public let url: URL

    /// Creates `run-<timestamp>-<pid>` under `base`, after pruning the runs
    /// there that finished cleanly. Nil, with a note on stderr, if the
    /// directory cannot be created: a run that cannot record is not worth
    /// failing over.
    public init?(under base: URL) {
        Self.pruneCleanRuns(under: base)

        // Local time, so the name lines up with what `ls -l` shows for the
        // files inside.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        formatter.timeZone = .current
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        url = base.appendingPathComponent(
            "run-\(stamp)-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        do {
            for kind in Kind.allCases {
                try FileManager.default.createDirectory(
                    at: url.appendingPathComponent(kind.rawValue, isDirectory: true),
                    withIntermediateDirectories: true)
            }
        } catch {
            FileHandle.standardError.write(Data(
                "fuzz: not recording cases, could not create \(url.path): \(error)\n".utf8))
            return nil
        }
    }

    public func directory(for kind: Kind) -> URL {
        url.appendingPathComponent(kind.rawValue, isDirectory: true)
    }

    /// Removes the runs under `base` whose `in-flight` directory is empty.
    public static func pruneCleanRuns(under base: URL) {
        let fileManager = FileManager.default
        for name in (try? fileManager.contentsOfDirectory(atPath: base.path)) ?? []
        where name.hasPrefix("run-") {
            let previous = base.appendingPathComponent(name, isDirectory: true)
            let inFlight = previous.appendingPathComponent(Kind.inFlight.rawValue).path
            let remaining = (try? fileManager.contentsOfDirectory(atPath: inFlight)) ?? []
            if remaining.isEmpty {
                try? fileManager.removeItem(at: previous)
            }
        }
    }

    /// Every case still in flight in any run under `base`: the suspects left
    /// behind by processes that died. Sorted by path.
    public static func inFlightFiles(under base: URL) -> [URL] {
        let fileManager = FileManager.default
        var files: [URL] = []
        for name in (try? fileManager.contentsOfDirectory(atPath: base.path)) ?? []
        where name.hasPrefix("run-") {
            let inFlight = base.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent(Kind.inFlight.rawValue, isDirectory: true)
            for file in (try? fileManager.contentsOfDirectory(atPath: inFlight.path)) ?? []
            where file.hasSuffix(".case") {
                files.append(inFlight.appendingPathComponent(file))
            }
        }
        return files.sorted { $0.path < $1.path }
    }
}

/// Leaves a trail on disk so that a case which never returns — a decoder stuck
/// in a loop, or one that allocates until the process is killed — can still be
/// identified once the process is gone.
///
/// Nothing measured *after* a decode can report a case that never finishes,
/// and a crashed process prints no seed. So the input is written out *before*
/// each decode and only removed when the shard completes. Whatever is left in
/// the run's `in-flight` directory after a process died is the set of
/// suspects: one file per shard that was mid-decode.
///
/// The in-flight file is memory-mapped and the record is copied into the
/// mapping, which is a few hundred nanoseconds and no system call. It has to
/// be: a `pwrite` per case is a microsecond on one thread but tens of
/// microseconds once thirty threads do it, as the kernel serializes them, and
/// at that point recording costs more than decoding. The stores land in the
/// page cache, which outlives the process, so a crash loses nothing. The
/// file is preallocated, so its tail past the record's `bytes:` count is
/// stale or zero; readers go by the header.
///
/// Two further records per shard are kept even after a clean run, as hints
/// for cases that do finish but should not cost what they cost: the slowest
/// decode, and the decode during which the process's peak resident size grew
/// the most. Peak memory is only sampled after decodes slower than a
/// millisecond — the sampling call serializes across threads just as badly
/// as a write, and a decode that allocated enough to matter was not fast —
/// and it is process-wide, so with concurrent shards the growth can be
/// credited to a neighbour: a strong hint rather than proof.
public final class FuzzRecorder {

    /// Room for any case the targets produce, several times over; grown on
    /// demand if one is larger. Sparse on disk until touched.
    static let initialCapacity = 256 << 10

    /// Decodes faster than this are not worth a peak-memory sample.
    static let memorySampleThresholdNanoseconds: UInt64 = 1_000_000

    private let fileName: String
    private let run: FuzzRunDirectory
    private let inFlightURL: URL
    private let descriptor: Int32
    private var mapping: UnsafeMutableRawPointer
    private var capacity: Int
    private let fields: [(String, String)]
    private var caseFields: [(String, String)] = []
    private var buffer: [UInt8] = []

    private var started: UInt64 = 0
    private var lastPeakResident = 0
    private var slowestNanoseconds: UInt64 = 0
    private var largestGrowth = 0

    /// `fields` head every record this recorder writes — the label and shard,
    /// typically. `fileName` names the shard's file in each subdirectory.
    /// Nil if the in-flight file cannot be opened and mapped.
    public init?(run: FuzzRunDirectory, fileName: String, fields: [(String, String)]) {
        self.run = run
        self.fileName = fileName
        inFlightURL = run.directory(for: .inFlight).appendingPathComponent(fileName)
        descriptor = open(inFlightURL.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return nil }
        capacity = Self.initialCapacity
        guard let mapping = Self.map(descriptor, capacity: capacity) else {
            close(descriptor)
            unlink(inFlightURL.path)
            return nil
        }
        self.mapping = mapping
        self.fields = fields + [("replay", FuzzRecord.replayHint)]
        lastPeakResident = Self.peakResidentBytes()
    }

    deinit {
        // The shard got through all of its cases, so nothing is in flight.
        munmap(mapping, capacity)
        close(descriptor)
        unlink(inFlightURL.path)
    }

    private static func map(_ descriptor: Int32, capacity: Int) -> UnsafeMutableRawPointer? {
        guard ftruncate(descriptor, off_t(capacity)) == 0,
              let pointer = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0),
              pointer != UnsafeMutableRawPointer(bitPattern: -1) else {
            return nil
        }
        return pointer
    }

    /// A file name safe for any label: `png-mutation-shard3.case`.
    public static func fileName(label: String, shard: Int) -> String {
        let safe = label.map { character -> Character in
            character.isASCII && (character.isLetter || character.isNumber)
                ? Character(character.lowercased()) : "-"
        }
        return String(safe) + "-shard\(shard).case"
    }

    /// Writes the case out before it runs. If the process never comes back
    /// from the decode, this file is what names the culprit. `fields` are the
    /// case's own: its target, iteration and seed.
    public func willDecode(_ bytes: [UInt8], fields: [(String, String)]) {
        caseFields = fields
        FuzzRecord.encode(fields: self.fields + fields, bytes: bytes, into: &buffer)
        if buffer.count > capacity {
            let grown = max(capacity * 2, (buffer.count + 4095) & ~4095)
            if let remapped = Self.map(descriptor, capacity: grown) {
                munmap(mapping, capacity)
                mapping = remapped
                capacity = grown
            }
        }
        buffer.withUnsafeBytes { raw in
            _ = memcpy(mapping, raw.baseAddress, min(raw.count, capacity))
        }
        started = DispatchTime.now().uptimeNanoseconds
    }

    /// Keeps the slowest and the most memory-hungry case of the shard. Both
    /// only grow, so after the first few cases this almost never writes.
    public func didDecode(_ bytes: [UInt8]) {
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        if elapsed > slowestNanoseconds {
            slowestNanoseconds = elapsed
            write(.slowest, bytes: bytes, extra: ("elapsed", "\(Double(elapsed) / 1_000_000) ms"))
        }
        guard elapsed >= Self.memorySampleThresholdNanoseconds else { return }
        let peak = Self.peakResidentBytes()
        let growth = peak - lastPeakResident
        lastPeakResident = peak
        if growth > largestGrowth {
            largestGrowth = growth
            write(.memory, bytes: bytes, extra: ("peak-resident-growth", "\(growth >> 20) MB (\(growth) bytes)"))
        }
    }

    private func write(_ kind: FuzzRunDirectory.Kind, bytes: [UInt8], extra: (String, String)) {
        var contents: [UInt8] = []
        FuzzRecord.encode(fields: fields + caseFields + [extra], bytes: bytes, into: &contents)
        let url = run.directory(for: kind).appendingPathComponent(fileName)
        try? Data(contents).write(to: url)
    }

    /// The process's high-water mark of resident memory.
    private static func peakResidentBytes() -> Int {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        #if os(Linux)
        return Int(usage.ru_maxrss) * 1024
        #else
        return Int(usage.ru_maxrss)
        #endif
    }
}

/// The on-disk form of one fuzz case: a short text header of `key: value`
/// lines, a blank line, then the input bytes verbatim. `head` shows the
/// header, and the fuzzer's `replay` command or the `FuzzReplay` test suite
/// feeds it back to the decoder. An in-flight file is preallocated, so only
/// the `bytes:` count says where the input ends; every other record is exact.
public enum FuzzRecord {
    public static let magic = "OmniPixel fuzz case"

    /// The `replay:` header line, telling a reader how to feed the file back.
    public static let replayHint =
        "swift run -c release OmniPixelFuzzer replay <this file>"
        + "  (or OMNIPIXEL_FUZZ_REPLAY=<this file> swift test --filter FuzzReplay)"

    public struct Contents: Sendable {
        public let fields: [String: String]
        public let bytes: [UInt8]

        /// Header plus input: the record's exact size, which a preallocated
        /// in-flight file exceeds.
        public let length: Int

        public var seed: UInt64 { fields["seed"].flatMap(UInt64.init) ?? 0 }
        public var target: String? { fields["target"] }
        public var iteration: Int? { fields["iteration"].flatMap(Int.init) }

        /// The header as one line, for logs: `label=png mutation seed=…`.
        public var summary: String {
            fields.filter { $0.key != "replay" }
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
        }
    }

    public struct FormatError: Error, CustomStringConvertible {
        public let description: String
    }

    /// Appends the record to `buffer`, which is cleared first. Takes a buffer
    /// rather than returning one so the per-case path can reuse its storage.
    public static func encode(fields: [(String, String)], bytes: [UInt8], into buffer: inout [UInt8]) {
        buffer.removeAll(keepingCapacity: true)
        buffer.append(contentsOf: magic.utf8)
        buffer.append(0x0A)
        for (key, value) in fields {
            buffer.append(contentsOf: key.utf8)
            buffer.append(contentsOf: ": ".utf8)
            buffer.append(contentsOf: value.utf8)
            buffer.append(0x0A)
        }
        buffer.append(contentsOf: "bytes: \(bytes.count)\n\n".utf8)
        buffer.append(contentsOf: bytes)
    }

    /// A complete record as bytes, for the one-off writes.
    public static func encoded(fields: [(String, String)], bytes: [UInt8]) -> Data {
        var buffer: [UInt8] = []
        encode(fields: fields, bytes: bytes, into: &buffer)
        return Data(buffer)
    }

    public static func decode(_ data: Data) throws -> Contents {
        let raw = [UInt8](data)
        guard raw.starts(with: magic.utf8) else {
            throw FormatError(description: "not a fuzz case record (missing \"\(magic)\" header)")
        }
        guard let separator = raw.indices.dropLast().first(where: { raw[$0] == 0x0A && raw[$0 + 1] == 0x0A })
        else {
            throw FormatError(description: "record has no blank line ending its header")
        }
        var fields: [String: String] = [:]
        for line in String(decoding: raw[..<separator], as: UTF8.self).split(separator: "\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        guard let count = fields["bytes"].flatMap(Int.init) else {
            throw FormatError(description: "record header lacks a \"bytes:\" count")
        }
        let start = separator + 2
        guard raw.count - start >= count else {
            throw FormatError(description: "record is truncated: header promises \(count) bytes, "
                + "\(raw.count - start) follow")
        }
        return Contents(fields: fields, bytes: Array(raw[start..<start + count]), length: start + count)
    }

    public static func decode(contentsOf url: URL) throws -> Contents {
        try decode(Data(contentsOf: url))
    }
}
