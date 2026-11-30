import Foundation
import OmniPixelFuzzing

/// Where confirmed problems go: one subdirectory per kind under the state
/// directory's `findings/`, each case as a record file plus a `.log` with
/// what was observed. Findings accumulate across sessions and are never
/// pruned by the tool.
struct Findings {
    enum Kind: String, CaseIterable {
        case crashes, hangs, violations
        /// Cases that stalled a worker past the limit yet returned when
        /// replayed alone: slow enough to matter, especially in company.
        case slow
        /// Suspects from a worker death that none of them reproduced alone.
        case unconfirmed
    }

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    func prepare() throws {
        for kind in Kind.allCases {
            try FileManager.default.createDirectory(
                at: self.directory(for: kind), withIntermediateDirectories: true)
        }
    }

    func directory(for kind: Kind) -> URL {
        directory.appendingPathComponent(kind.rawValue, isDirectory: true)
    }

    func count(_ kind: Kind) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory(for: kind).path)) ?? [])
            .filter { $0.hasSuffix(".case") }.count
    }

    /// `png-mutation-iteration1234-seed567.case`, or the record's own file
    /// name with a timestamp if it predates the target and iteration fields.
    static func fileName(for record: FuzzRecord.Contents, fallback: String) -> String {
        if let target = record.target, let iteration = record.iteration {
            return "\(target)-iteration\(iteration)-seed\(record.seed).case"
        }
        let stamp = Int(Date().timeIntervalSince1970)
        return "\(stamp)-\(fallback)"
    }

    /// Files a record under `kind` with a companion `.log`. Returns the
    /// record's new location.
    @discardableResult
    func file(_ kind: Kind, record data: Data, named name: String, notes: String) -> URL {
        let destination = directory(for: kind).appendingPathComponent(name)
        try? data.write(to: destination)
        let log = destination.deletingPathExtension().appendingPathExtension("log")
        try? Data(notes.utf8).write(to: log)
        return destination
    }

    /// Files a case the worker caught itself: a contract violation, which
    /// does not kill the process and so needs no post-mortem.
    func fileViolation(target: FuzzTarget, iteration: Int, seed: UInt64, bytes: [UInt8], message: String) -> URL {
        let data = FuzzRecord.encoded(
            fields: [
                ("label", target.label),
                ("target", target.name),
                ("iteration", String(iteration)),
                ("seed", String(seed)),
                ("violation", message),
                ("replay", FuzzRecord.replayHint),
            ],
            bytes: bytes)
        let name = "\(target.name)-iteration\(iteration)-seed\(seed).case"
        return file(.violations, record: data, named: name,
                    notes: "\(Date())\n\(target.label), iteration \(iteration), seed \(seed)\n\(message)\n")
    }
}
