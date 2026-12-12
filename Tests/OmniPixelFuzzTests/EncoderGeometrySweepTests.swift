import Foundation
import Testing
import OmniPixel

#if canImport(ImageIO)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

/// Conformant streams across the frame sizes where decoder edge cases live.
///
/// Mutation fuzzing never changes a frame's dimensions and its coding
/// parameters coherently, so a decoder bug that needs a particular geometry
/// — the last superblock of a 321-sample plane, a conformance window that
/// crops an odd width, a 4:2:2 chroma plane — only shows up with real encoder
/// output of that shape. This sweeps one side across the 4/8/16/64/128-sample
/// block boundaries and the 64/128/256-sample restoration units, in every
/// chroma format the encoders offer, and requires each file to decode to the
/// right size and to resemble its source.
///
/// AVIF comes from the bundled `libavif/avifenc` and is checked against
/// `avifdec`; HEIC comes from ImageIO and is checked against ImageIO's own
/// decode. Both parts skip silently where the encoder is unavailable.
///
/// Several hundred encodes and decodes take over a minute, so like the
/// randomized suites this is off by default: `swift test --filter
/// GeometrySweep`, or any fuzz run, turns it on.
@Suite("GeometrySweep", .tags(.fuzz),
       .enabled(if: FuzzGate.isEnabled || FuzzGate.filterMentions("sweep"),
                "Off by default; run `swift test --filter GeometrySweep` or set OMNIPIXEL_FUZZ=1."))
struct EncoderGeometrySweepTests {
    /// Sides on and around every block boundary the decoders care about.
    static let sides = [1, 2, 3, 5, 7, 8, 9, 15, 16, 17, 31, 33, 63, 64, 65,
                        127, 129, 255, 257, 319, 321, 322, 323, 383, 385, 511, 513]

    /// The other side. Large enough that libaom picks its 256-sample
    /// restoration units (it does so above 352×288), which is the setting
    /// that reached the restoration-unit trap in the December 2026 audit.
    static let partner = 512

    struct Case: Sendable, CustomTestStringConvertible {
        var width: Int
        var height: Int
        var format: String
        var superblock: Int

        var testDescription: String { "\(width)×\(height) \(format) sb\(superblock)" }
    }

    static let avifCases: [Case] = {
        var cases: [Case] = []
        for side in sides {
            for (width, height) in [(side, partner), (partner, side)] {
                for format in ["420", "444", "422", "400"] {
                    cases.append(Case(width: width, height: height, format: format, superblock: 64))
                }
                cases.append(Case(width: width, height: height, format: "420", superblock: 128))
            }
        }
        return cases
    }()

    static let heicCases: [Case] = sides.flatMap { side in
        [Case(width: side, height: partner, format: "420", superblock: 64),
         Case(width: partner, height: side, format: "420", superblock: 64)]
    }

    // MARK: AVIF

    #if os(macOS)
    @Test("every AVIF geometry decodes", arguments: avifCases)
    func avifGeometry(_ testCase: Case) throws {
        guard let encoder = Self.bundledToolPath("avifenc"),
              let referenceDecoder = Self.bundledToolPath("avifdec") else { return }
        let source = Self.source(width: testCase.width, height: testCase.height)
        let directory = FileManager.default.temporaryDirectory
        let name = "OmniPixel-sweep-\(testCase.width)x\(testCase.height)-\(testCase.format)-\(testCase.superblock)"
        let pngURL = directory.appendingPathComponent(name + ".png")
        let avifURL = directory.appendingPathComponent(name + ".avif")
        let referenceURL = directory.appendingPathComponent(name + "-reference.png")
        try source.encoded(as: .png).write(to: pngURL)
        try? FileManager.default.removeItem(at: avifURL)
        try? FileManager.default.removeItem(at: referenceURL)
        defer {
            try? FileManager.default.removeItem(at: pngURL)
            try? FileManager.default.removeItem(at: avifURL)
            try? FileManager.default.removeItem(at: referenceURL)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: encoder)
        process.arguments = [
            "-s", "8", "-q", "60", "-j", "2", "-y", testCase.format,
            "-a", "enable-restoration=1", "-a", "sb-size=\(testCase.superblock)",
            pngURL.path, avifURL.path,
        ]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "avifenc failed for \(testCase)")

        let image = try Image(data: Data(contentsOf: avifURL))
        #expect(image.width == testCase.width && image.height == testCase.height)

        // The reference decode, with the chroma upsampling this library uses
        // (nearest), so the comparison isolates reconstruction from
        // resampling choices.
        let decode = Process()
        decode.executableURL = URL(fileURLWithPath: referenceDecoder)
        decode.arguments = ["-j", "2", "-u", "nearest", avifURL.path, referenceURL.path]
        decode.standardOutput = Pipe()
        decode.standardError = Pipe()
        try decode.run()
        decode.waitUntilExit()
        try #require(decode.terminationStatus == 0, "avifdec failed for \(testCase)")
        let reference = try Image(data: Data(contentsOf: referenceURL))
        let psnr = Self.psnr(image, reference)
        #expect(psnr > 40, "PSNR \(psnr) against avifdec for \(testCase)")
    }

    private static func bundledToolPath(_ tool: String) -> String? {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = root.appendingPathComponent("libavif/\(tool)").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }
    #endif

    // MARK: HEIC

    #if canImport(ImageIO)
    @Test("every HEIC geometry decodes", arguments: heicCases)
    func heicGeometry(_ testCase: Case) throws {
        let source = Self.source(width: testCase.width, height: testCase.height)
        var pixelData = [UInt8](repeating: 255, count: source.width * source.height * 4)
        for y in 0..<source.height {
            for x in 0..<source.width {
                let pixel = source[x, y]
                let i = (y * source.width + x) * 4
                pixelData[i] = pixel.red
                pixelData[i + 1] = pixel.green
                pixelData[i + 2] = pixel.blue
            }
        }
        let context = try #require(CGContext(
            data: &pixelData, width: source.width, height: source.height,
            bitsPerComponent: 8, bytesPerRow: source.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let cgImage = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            output, UTType.heic.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, cgImage, [
            kCGImageDestinationLossyCompressionQuality: 0.9,
        ] as CFDictionary)
        // ImageIO declines some sizes; that is the encoder's limit, not ours.
        guard CGImageDestinationFinalize(destination) else { return }

        let data = output as Data
        let image = try Image(data: data)
        #expect(image.width == testCase.width && image.height == testCase.height)

        let imageSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let referenceImage = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        var referencePixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let referenceContext = try #require(CGContext(
            data: &referencePixels, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        referenceContext.draw(referenceImage, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var reference = Image(width: image.width, height: image.height)
        for y in 0..<image.height {
            for x in 0..<image.width {
                let i = (y * image.width + x) * 4
                reference[x, y] = RGBA(red: referencePixels[i], green: referencePixels[i + 1], blue: referencePixels[i + 2])
            }
        }
        let psnr = Self.psnr(image, reference)
        #expect(psnr > 40, "PSNR \(psnr) against ImageIO for \(testCase)")
    }
    #endif

    // MARK: Support

    /// Gentle gradients with hashed luma noise on top: compressible enough
    /// to encode fast, textured enough that the encoders keep their in-loop
    /// filters on. The gradients have a fixed slope per pixel rather than
    /// spanning the full range, so a 3-pixel-wide image does not carry a
    /// chroma edge that nearest and bilinear upsampling would reconstruct
    /// differently — the comparison is meant to catch wrong samples, not
    /// resampling choices.
    static func source(width: Int, height: Int) -> Image {
        var image = Image(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                var hash = UInt32(truncatingIfNeeded: x &* 73_856_093 ^ y &* 19_349_663)
                hash ^= hash >> 13
                hash = hash &* 0x5BD1_E995
                hash ^= hash >> 15
                let noise = Int(hash & 31) - 16
                func channel(_ value: Int) -> UInt8 { UInt8(min(255, max(0, value))) }
                image[x, y] = RGBA(
                    red: channel(48 + x / 4 + noise),
                    green: channel(48 + y / 4 + noise),
                    blue: channel(128 + (x - y) / 8 + noise)
                )
            }
        }
        return image
    }

    /// RGB PSNR between two decodes of the same file.
    static func psnr(_ a: Image, _ b: Image) -> Double {
        guard a.width == b.width, a.height == b.height else { return 0 }
        var sum = 0.0
        for y in 0..<a.height {
            for x in 0..<a.width {
                let p = a[x, y]
                let q = b[x, y]
                for (u, v) in [(p.red, q.red), (p.green, q.green), (p.blue, q.blue)] {
                    let d = Double(Int(u) - Int(v))
                    sum += d * d
                }
            }
        }
        let mse = sum / Double(a.width * a.height * 3)
        return mse == 0 ? 99 : 10 * (log10(255.0 * 255.0) - log10(mse))
    }
}
