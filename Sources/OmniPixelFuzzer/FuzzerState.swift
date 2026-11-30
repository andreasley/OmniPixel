import Foundation

/// What survives between sessions: where each target's cursor is, which
/// cases are known to be fatal, and running totals for the status report.
///
/// Every case is a pure function of the base seed and its iteration, so a
/// cursor is all it takes to carry on, and an iteration is all it takes to
/// steer around a known crash until the library is fixed.
struct FuzzerState: Codable {
    struct Totals: Codable {
        var cases = 0
        var decoded = 0
        var violations = 0
        var seconds = 0.0
    }

    /// Base seed. Fixed for the life of the state directory; changing it
    /// would make every cursor and skip list meaningless.
    var seed: UInt64
    var created = Date()
    var lastRun: Date?
    var sessions = 0
    var secondsFuzzed = 0.0

    /// Next iteration to run, per target. Everything below it has run.
    var cursors: [String: Int] = [:]

    /// Iterations known to crash or hang the process, per target.
    var skipped: [String: [Int]] = [:]

    var totals: [String: Totals] = [:]

    static let defaultSeed: UInt64 = 0x243F_6A88

    static func load(from url: URL) throws -> FuzzerState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(FuzzerState.self, from: Data(contentsOf: url))
    }

    /// Loads the state, or creates one with `seed`. Refuses a seed that
    /// disagrees with an existing state rather than silently invalidating it.
    static func loadOrCreate(at url: URL, seed requested: UInt64?) throws -> FuzzerState {
        if let existing = try load(from: url) {
            if let requested, requested != existing.seed {
                throw UsageError(description: "\(url.path) was created with seed \(existing.seed); "
                    + "use another --state directory for seed \(requested)")
            }
            return existing
        }
        return FuzzerState(seed: requested ?? defaultSeed)
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    mutating func skip(target: String, iteration: Int) {
        var list = skipped[target] ?? []
        guard !list.contains(iteration) else { return }
        list.append(iteration)
        list.sort()
        skipped[target] = list
    }
}
