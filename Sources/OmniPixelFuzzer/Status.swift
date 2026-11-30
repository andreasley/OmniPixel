import Foundation
import OmniPixelFuzzing

/// `status`: the saved state as a table, plus what has been found.
enum Status {
    static func report(_ options: Options) -> String {
        guard let state = try? FuzzerState.load(from: options.stateURL) else {
            return "no state at \(options.stateURL.path); nothing has been fuzzed there yet"
        }
        return report(state, options: options)
    }

    static func report(_ state: FuzzerState, options: Options) -> String {
        var lines: [String] = []
        lines.append("state: \(options.stateDirectory.path)")
        lines.append("seed \(state.seed), \(state.sessions) session(s), "
            + "\(duration(state.secondsFuzzed)) fuzzed"
            + (state.lastRun.map { ", last run \(timestamp($0))" } ?? ""))
        lines.append("")

        let names = FuzzTarget.all.map(\.name)
        let unknown = Set(state.cursors.keys).subtracting(names).sorted()
        let totalSeconds = state.totals.values.reduce(0) { $0 + $1.seconds }
        let header = pad("target", 20) + pad("cursor", 12) + pad("cases", 12)
            + pad("decoded", 9) + pad("per thread/s", 14) + pad("time", 7) + pad("skipped", 8) + "note"
        lines.append(header)
        lines.append(String(repeating: "-", count: header.count))
        for name in names + unknown {
            let totals = state.totals[name] ?? .init()
            let cursor = state.cursors[name] ?? 0
            let decoded = totals.cases > 0
                ? String(format: "%.1f%%", 100 * Double(totals.decoded) / Double(totals.cases)) : "-"
            let rate = totals.seconds > 0 ? grouped(Int(Double(totals.cases) / totals.seconds)) : "-"
            let time = totalSeconds > 0 ? String(format: "%.0f%%", 100 * totals.seconds / totalSeconds) : "-"
            let skipped = state.skipped[name]?.count ?? 0
            var note = ""
            if let target = FuzzTarget.named(name), target.expectsDecodes, totals.cases >= 1_000, totals.decoded == 0 {
                note = "nothing decodes; mutations too destructive?"
            } else if totals.violations > 0 {
                note = "\(totals.violations) violation(s)"
            } else if unknown.contains(name) {
                note = "no longer a target"
            }
            lines.append(pad(name, 20) + pad(grouped(cursor), 12) + pad(grouped(totals.cases), 12)
                + pad(decoded, 9) + pad(rate, 14) + pad(time, 7) + pad(String(skipped), 8) + note)
        }

        let findings = Findings(directory: options.findingsDirectory)
        let counts = Findings.Kind.allCases.map { "\(findings.count($0)) \($0.rawValue)" }
        lines.append("")
        lines.append("findings: \(counts.joined(separator: ", ")) in \(options.findingsDirectory.path)")
        return lines.joined(separator: "\n")
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
    }

    static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \(total % 3600 / 60)m"
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
