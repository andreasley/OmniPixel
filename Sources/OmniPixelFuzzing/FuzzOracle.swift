import Foundation
import OmniPixel

/// What a decoder did with one input.
public enum FuzzVerdict: Sendable, Equatable {
    /// Produced a self-consistent image.
    case decoded
    /// Threw an `ImageError`, which is the contract for bad data.
    case rejected
    /// Returned, but broke the contract: an impossible image, or an error of
    /// the wrong type. The message says which.
    case violation(String)
}

/// The contract every decoder is held to: given arbitrary bytes, it either
/// produces a self-consistent image or throws an `ImageError`.
///
/// A trap — an array bounds check, an arithmetic overflow, a failed
/// precondition — takes the whole process down, and catching that is the reason
/// fuzzing exists here: much of the decoding hot path works through raw
/// pointers, where the compiler cannot check the arithmetic. A decoder that
/// loops instead of rejecting shows up as a case that never returns.
///
/// Neither outcome leaves a message behind, so when given a recorder the
/// oracle writes each input to disk *before* decoding it; what is still on
/// disk after the process died names the culprit.
public struct FuzzOracle {
    public let label: String
    private let recorder: FuzzRecorder?

    /// Pass nil to decode without leaving a trail, as a replay does.
    public init(label: String, recorder: FuzzRecorder? = nil) {
        self.label = label
        self.recorder = recorder
    }

    /// Decodes and checks the contract. `target` and `iteration` go into the
    /// record, so a case left behind by a dead process can be skipped once it
    /// is known to be fatal.
    public func check(_ bytes: [UInt8], seed: UInt64, target: FuzzTarget? = nil, iteration: Int? = nil) -> FuzzVerdict {
        if let recorder {
            var fields: [(String, String)] = []
            if let target { fields.append(("target", target.name)) }
            if let iteration { fields.append(("iteration", String(iteration))) }
            fields.append(("seed", String(seed)))
            recorder.willDecode(bytes, fields: fields)
        }
        defer { recorder?.didDecode(bytes) }
        do {
            let image = try Image(data: Data(bytes))
            if image.width <= 0 {
                return .violation("decoded a non-positive width")
            }
            if image.height <= 0 {
                return .violation("decoded a non-positive height")
            }
            if image.pixels.count != image.width * image.height {
                return .violation("pixel buffer disagrees with the dimensions")
            }
            return .decoded
        } catch is ImageError {
            // Rejecting bad data is the expected outcome.
            return .rejected
        } catch {
            return .violation("threw \(type(of: error)) rather than an ImageError: \(error)")
        }
    }
}
