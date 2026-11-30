import Foundation
import Testing
import OmniPixel
import OmniPixelFuzzing

/// A case file written by `FuzzRecorder`, named for the test output.
struct FuzzRecordFile: Sendable, CustomTestStringConvertible {
    let url: URL

    /// `in-flight/png-mutation-shard3.case`: enough to tell the suspects apart.
    var testDescription: String {
        url.pathComponents.suffix(2).joined(separator: "/")
    }
}

/// Resolves `OMNIPIXEL_FUZZ_REPLAY`, which may name one case file or a
/// directory of them — a dead run's `in-flight` directory, typically.
enum FuzzReplay {
    static let path: String? = {
        guard let path = ProcessInfo.processInfo.environment["OMNIPIXEL_FUZZ_REPLAY"],
              !path.isEmpty else { return nil }
        return path
    }()

    static let files: [FuzzRecordFile] = {
        guard let path else { return [] }
        let url = URL(fileURLWithPath: path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return []
        }
        guard isDirectory.boolValue else { return [FuzzRecordFile(url: url)] }
        let found = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "case" }
            .sorted { $0.path < $1.path } ?? []
        return found.map(FuzzRecordFile.init)
    }()
}

/// Feeds recorded cases back to the decoder, one test case per file, so the
/// name of whichever never returns is right there in the output — and so the
/// case can be run on its own under a debugger or Instruments.
///
/// No time limit on purpose: this is the suite you attach a debugger to while
/// it hangs.
@Suite("FuzzReplay", .tags(.fuzz),
       .enabled(if: FuzzReplay.path != nil,
                "Set OMNIPIXEL_FUZZ_REPLAY to a recorded case file, or a directory of them."))
struct FuzzReplayTests {

    @Test("the replay path names at least one recorded case")
    func replayPathHoldsCases() {
        #expect(!FuzzReplay.files.isEmpty,
                "no .case files at OMNIPIXEL_FUZZ_REPLAY=\(FuzzReplay.path ?? "")")
    }

    @Test("a recorded case decodes or is rejected, not fatal", arguments: FuzzReplay.files)
    func replaysRecordedCase(file: FuzzRecordFile) throws {
        let record = try FuzzRecord.decode(contentsOf: file.url)
        let oracle = FuzzOracle(label: "replay of \(file.testDescription)")

        let started = DispatchTime.now().uptimeNanoseconds
        let decoded = oracle.expect(record.bytes, seed: record.seed)
        let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000

        // Swift Testing has no non-failing log, so the measurement that
        // motivated the replay goes to stderr.
        let outcome = decoded ? "decoded" : "rejected"
        let message = "fuzz replay \(file.testDescription): \(outcome) in \(milliseconds) ms (\(record.summary))\n"
        FileHandle.standardError.write(Data(message.utf8))
    }
}
