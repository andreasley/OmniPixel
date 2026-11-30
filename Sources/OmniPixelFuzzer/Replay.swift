import Foundation
import OmniPixel
import OmniPixelFuzzing

/// `replay FILE|DIR...`: decodes recorded cases in this process, one after
/// another, and reports each. The supervisor runs one of these per suspect
/// so that a crash or hang is attributed to exactly one file; on the command
/// line it is how a finding is reproduced under a debugger or Instruments.
enum Replay {
    /// Exit status when a case broke the contract without trapping.
    static let violationStatus: Int32 = 2

    static func run(paths: [String], options: Options) -> Int32 {
        let files = paths.flatMap(expand)
        guard !files.isEmpty else {
            Log.shared.warn("no .case files at \(paths.joined(separator: ", "))")
            return 1
        }
        var status: Int32 = 0
        for file in files {
            let record: FuzzRecord.Contents
            do {
                record = try FuzzRecord.decode(contentsOf: file)
            } catch {
                print("\(file.lastPathComponent): unreadable: \(error)")
                status = max(status, 1)
                continue
            }
            // The line goes out before the decode, so a trap mid-way leaves
            // the file name in the output.
            print("\(file.lastPathComponent): \(record.summary)")
            fflush(stdout)

            // The self-test hooks apply here too, so an injected fault is
            // confirmed in isolation the way a real one would be.
            if let inject = options.injectCrash, inject.target == record.target, inject.iteration == record.iteration {
                fatalError("injected crash (self-test) replaying \(file.lastPathComponent)")
            }
            if let inject = options.injectHang, inject.target == record.target, inject.iteration == record.iteration {
                while true { Thread.sleep(forTimeInterval: 60) }
            }

            let started = DispatchTime.now().uptimeNanoseconds
            let verdict = onDecodeThread {
                FuzzOracle(label: record.fields["label"] ?? "replay").check(record.bytes, seed: record.seed)
            }
            let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            let elapsed = String(format: "%.2f ms", milliseconds)
            switch verdict {
            case .decoded:
                print("  decoded in \(elapsed)")
            case .rejected:
                print("  rejected in \(elapsed)")
            case .violation(let message):
                print("  VIOLATION in \(elapsed): \(message)")
                status = max(status, violationStatus)
            }
            fflush(stdout)
        }
        return status
    }

    /// A path to its case files: itself, or every `.case` beneath a directory.
    static func expand(_ path: String) -> [URL] {
        let url = URL(fileURLWithPath: path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
        guard isDirectory.boolValue else { return [url] }
        return FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "case" }
            .sorted { $0.path < $1.path } ?? []
    }
}
