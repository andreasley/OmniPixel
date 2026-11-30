import Foundation
import OmniPixel

/// Where the fuzzing support finds the repository it was built from.
///
/// Both the test target and the fuzzer executable are developer tools that only
/// run from a checkout, so the source path baked in at compile time is the
/// most reliable anchor: it is the same whether the process is launched by
/// `swift test`, `swift run` or Xcode, whatever the working directory.
public enum FuzzPaths {
    /// Sources/OmniPixelFuzzing/FuzzCorpus.swift → repository root.
    public static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The repository's sample files, which cover the decode-only formats.
    public static let samplesDirectory = repositoryRoot.appendingPathComponent("Samples", isDirectory: true)
}

/// Valid files for the mutator to work from. Our encoders cover most formats;
/// the bundled sample files cover the ones the library only decodes.
public enum FuzzCorpus {

    /// A small image with gradients, flat runs and partial transparency, so
    /// every encoder has something to compress and something to quantize.
    public static func sampleImage(width: Int, height: Int) -> Image {
        var image = Image(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                image[x, y] = RGBA(
                    red: UInt8((x * 7 + y * 3) % 256),
                    green: UInt8((x + y * 11) % 256),
                    blue: UInt8(x < width / 2 ? 40 : (x * y) % 256),
                    alpha: UInt8((x + y) % 5 == 0 ? 90 : 255)
                )
            }
        }
        return image
    }

    /// Encoded seeds for a format, or an empty array if the format has no encoder.
    public static func encodedSeeds(for format: ImageFormat) -> [Data] {
        [(1, 1), (5, 3), (17, 13), (64, 48)].compactMap { width, height in
            try? sampleImage(width: width, height: height).encoded(as: format)
        }
    }

    /// The repository's sample files, which cover the decode-only formats.
    /// Empty if the `Samples/` directory is missing from the checkout.
    public static let sampleFiles: [(name: String, data: Data)] = {
        let directory = FuzzPaths.samplesDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted().compactMap { name in
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  !data.isEmpty else {
                return nil
            }
            return (name, data)
        }
    }()
}
