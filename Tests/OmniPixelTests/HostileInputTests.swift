import Foundation
import Testing
@testable import OmniPixel

/// Regression tests for the inputs found in the security audits (see
/// Audits/SECURITY-AUDIT-2026-08-29.md and Audits/SECURITY-AUDIT-2026-12-12.md).
/// Each used to trap, exhaust the stack, or run effectively forever. The contract most of them check is
/// deliberately weak — return an image or throw, but do not take the process
/// down — because for hostile input that is the whole requirement. Where a
/// specific rejection or a specific bound is the point, the test says so.
@Suite struct HostileInputTests {
    private func svg(_ text: String) -> Data { Data(text.utf8) }

    /// Decoding must end in a value or an `ImageError`, never a trap.
    private func decodesOrThrows(_ document: String) {
        do {
            _ = try Image(svgData: svg(document))
        } catch is ImageError {
            // Rejection is the expected outcome for most of these.
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    // MARK: SVG — coordinate conversion

    /// `Int(_:)` traps on non-finite values and on anything outside Int's
    /// range, so every device-coordinate-to-pixel conversion has to clamp
    /// while still in floating point.
    @Test(arguments: [
        // A coordinate far outside Int's range.
        #"<svg width="100" height="100"><path d="M0 0L1e30 1e30L0 100Z" fill="black"/></svg>"#,
        // viewBox scaling inflates modest coordinates to infinity.
        #"<svg width="10" height="10" viewBox="0 0 1e-300 1e-300"><rect width="1e300" height="1e300" fill="black"/></svg>"#,
        // The same, through a transform.
        #"<svg width="10" height="10"><g transform="matrix(1e200 0 0 1e200 0 0)"><rect width="5" height="5"/></g></svg>"#,
        // Every edge degenerate, leaving the bounding box at its sentinels.
        #"<svg width="10" height="10"><path d="M0 0L0 0Z" fill="black"/></svg>"#,
    ])
    func extremeCoordinatesDoNotTrap(_ document: String) {
        decodesOrThrows(document)
    }

    /// A span narrower than the rasterizer's epsilon must not select the
    /// pixel before the one it starts in.
    @Test(arguments: [
        #"<svg width="10" height="10"><rect x="0" y="0" width="0.0000000000001" height="5" fill="black"/></svg>"#,
        #"<svg width="10" height="10"><rect x="-10" y="1" width="10.0000000000001" height="5" fill="black"/></svg>"#,
    ])
    func subPixelSpansStayInTheCoverageBuffer(_ document: String) {
        decodesOrThrows(document)
    }

    // MARK: SVG — sizing

    /// Shrinking to the pixel budget preserves the aspect ratio, so an
    /// extreme ratio left the long side above both the budget and Int.max
    /// once the short side rounded down to a single pixel.
    /// Checked on the computed size rather than by rasterizing: these
    /// documents legitimately ask for the largest image the library allows,
    /// and allocating a gigabyte per case is what the limit exists to permit,
    /// not something worth doing four times over in a test run.
    @Test(arguments: [
        #"<svg width="1e30" height="0.5"></svg>"#,
        #"<svg width="1e9" height="0.5"></svg>"#,
        #"<svg width="0.5" height="1e9"></svg>"#,
        #"<svg width="1e300" height="1e300"></svg>"#,
        #"<svg width="1e300" height="1"></svg>"#,
    ])
    func extremeAspectRatioRespectsThePixelBudget(_ document: String) throws {
        let root = try SVGXMLParser.parse(svg(document))
        let size = try SVGCodec.pixelSize(of: root, requestedWidth: nil, requestedHeight: nil)
        #expect(size.width >= 1)
        #expect(size.height >= 1)
        #expect(size.width * size.height <= SVGSizeLimits.standard.maxIntrinsicPixelCount)
        #expect(size.width <= SVGSizeLimits.standard.maxIntrinsicSideLength)
        #expect(size.height <= SVGSizeLimits.standard.maxIntrinsicSideLength)
    }

    /// A document's own size is a hint, so a corrupted width is scaled down
    /// to the intrinsic budget with the aspect ratio kept — 64 MB rather
    /// than the gigabyte the library-wide budget allows. Found by the
    /// fuzzer: a 3.7 KB sample with its width mutated to 1,021,024 took five
    /// seconds and a gigabyte per case.
    @Test func oversizedDocumentsRenderWithinTheIntrinsicBudget() throws {
        let root = try SVGXMLParser.parse(svg(#"<svg width="1021024" viewBox="0 0 1024 1024"/>"#))
        let size = try SVGCodec.pixelSize(of: root, requestedWidth: nil, requestedHeight: nil)
        #expect(size.width == 4096)
        #expect(size.height == 4096)

        let wide = try SVGXMLParser.parse(svg(#"<svg width="1000000" height="100"/>"#))
        let wideSize = try SVGCodec.pixelSize(of: wide, requestedWidth: nil, requestedHeight: nil)
        #expect(wideSize.width == SVGSizeLimits.standard.maxIntrinsicSideLength)
        #expect(wideSize.height == 2)
    }

    /// The limits are a parameter, for a renderer that wants more or a
    /// thumbnailer that wants less, and a process-wide default for the
    /// `Image(data:)` path, which has nowhere to pass one. Configured values
    /// still cannot escape the library-wide budget.
    @Test func intrinsicLimitsAreConfigurable() throws {
        let banner = try SVGXMLParser.parse(svg(#"<svg width="40000" height="200"/>"#))
        let wider = SVGSizeLimits(maxIntrinsicPixelCount: 1 << 24, maxIntrinsicSideLength: 65_536)
        let raised = try SVGCodec.pixelSize(of: banner, requestedWidth: nil, requestedHeight: nil, limits: wider)
        #expect(raised.width == 40_000)
        #expect(raised.height == 200)

        let thumbnail = SVGSizeLimits(maxIntrinsicPixelCount: 256 * 256, maxIntrinsicSideLength: 256)
        let lowered = try SVGCodec.pixelSize(of: banner, requestedWidth: nil, requestedHeight: nil, limits: thumbnail)
        #expect(lowered.width == 256)
        #expect(lowered.height == 1)

        let unbounded = SVGSizeLimits(maxIntrinsicPixelCount: Int.max, maxIntrinsicSideLength: Int.max)
        let huge = try SVGXMLParser.parse(svg(#"<svg width="1e300" height="1e300"/>"#))
        let capped = try SVGCodec.pixelSize(of: huge, requestedWidth: nil, requestedHeight: nil, limits: unbounded)
        #expect(capped.width * capped.height <= Image.maxPixelCount)

        // The default is read per decode. Raised rather than lowered here,
        // since other tests decode small documents concurrently.
        let before = SVGSizeLimits.default
        defer { SVGSizeLimits.default = before }
        SVGSizeLimits.default.maxIntrinsicSideLength = 65_536
        let image = try Image(data: svg(#"<svg width="20000" height="10"/>"#))
        #expect(image.width == 20_000)
        #expect(image.height == 10)
    }

    /// With one dimension given, the other comes from the document, so the
    /// intrinsic budget still applies; with both given the caller has asked
    /// for that size and gets the library-wide budget, as `Image(width:height:)`
    /// would.
    @Test func requestedSizesRespectThePixelBudget() throws {
        let root = try SVGXMLParser.parse(svg(#"<svg width="10" height="10"/>"#))
        let oneSide = try SVGCodec.pixelSize(of: root, requestedWidth: 100_000, requestedHeight: nil)
        #expect(oneSide.width * oneSide.height <= SVGSizeLimits.standard.maxIntrinsicPixelCount)
        #expect(oneSide.width == 4096)

        let both = try SVGCodec.pixelSize(of: root, requestedWidth: 8192, requestedHeight: 8192)
        #expect(both.width == 8192)
        #expect(both.height == 8192)

        let absurd = try SVGCodec.pixelSize(of: root, requestedWidth: Int.max, requestedHeight: 1)
        #expect(absurd.width * absurd.height <= Image.maxPixelCount)
    }

    // MARK: SVG — recursion and expansion

    /// Stack exhaustion is a signal, not a Swift error, so nesting has to be
    /// rejected before the recursion gets deep enough to matter.
    @Test func deeplyNestedElementsAreRejected() {
        let open = String(repeating: "<g>", count: 6000)
        let close = String(repeating: "</g>", count: 6000)
        #expect(throws: ImageError.self) {
            _ = try Image(svgData: svg("<svg width=\"10\" height=\"10\">\(open)\(close)</svg>"))
        }
        // Also inside <defs>, which the renderer never walks — so the parser
        // itself has to be the one that stops.
        #expect(throws: ImageError.self) {
            _ = try Image(svgData: svg(
                "<svg width=\"10\" height=\"10\"><defs>\(open)\(close)</defs></svg>"))
        }
    }

    /// Nesting within the limit still has to render.
    @Test func moderatelyNestedElementsStillRender() throws {
        let depth = SVGXMLParser.maxElementDepth / 2
        let document = "<svg width=\"8\" height=\"8\">"
            + String(repeating: "<g>", count: depth)
            + #"<rect width="8" height="8" fill="black"/>"#
            + String(repeating: "</g>", count: depth) + "</svg>"
        let image = try Image(svgData: svg(document))
        #expect(image[0, 0].alpha == 255)
    }

    /// A `use` may reference a subtree containing further `use` elements, so
    /// expansion is exponential in the nesting depth. The depth limit bounds
    /// neither the breadth nor the traversal, and a chain that bottoms out at
    /// that limit draws nothing at all — spending no geometry budget while
    /// still describing on the order of 10^12 visits.
    @Test(.timeLimit(.minutes(1)))
    func exponentialUseExpansionTerminates() throws {
        var document = "<svg width=\"64\" height=\"64\"><defs>"
            + #"<rect id="l0" width="4" height="4" fill="black"/>"#
        for level in 1...12 {
            document += "<g id=\"l\(level)\">"
                + String(repeating: "<use href=\"#l\(level - 1)\"/>", count: 10)
                + "</g>"
        }
        document += "</defs><use href=\"#l12\"/></svg>"
        _ = try Image(svgData: svg(document))
    }

    /// One curve with far-flung control points subdivides all the way to the
    /// depth limit, which is 2^24 points if nothing caps the count.
    @Test(.timeLimit(.minutes(1)))
    func degenerateBezierTerminates() throws {
        _ = try Image(svgData: svg(
            #"<svg width="64" height="64"><path d="M0 0C1e14 1e14 1e14 -1e14 1 0" fill="black"/></svg>"#))
    }

    /// Round joins emit a whole polygon per vertex and the segment count
    /// grows as the stroke widens, so the outline is vertices × segments and
    /// a document controls both factors.
    @Test(.timeLimit(.minutes(2)))
    func wideRoundJoinedStrokeTerminates() throws {
        var points = ""
        for index in 0..<20000 {
            points += "\(index % 97) \(index % 89) "
        }
        _ = try Image(svgData: svg(
            "<svg width=\"64\" height=\"64\"><polyline stroke=\"black\" "
            + "stroke-width=\"1000000\" stroke-linejoin=\"round\" points=\"\(points)\"/></svg>"))
    }

    /// The bundled icons must still rasterize, so none of the new budgets
    /// rejects ordinary artwork.
    @Test func ordinaryStrokedArtworkStillRenders() throws {
        let document = """
        <svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48">
          <path d="M8 40 C 8 8, 40 8, 40 40 Z" fill="none" stroke="black"
                stroke-width="3" stroke-linejoin="round" stroke-linecap="round"/>
          <circle cx="24" cy="24" r="6" fill="red"/>
        </svg>
        """
        let image = try Image(svgData: svg(document))
        #expect(image.width == 48)
        #expect(image[24, 24].red > 100)
    }

    // MARK: JPEG

    /// A 16-bit quantization table combined with a progressive scan's point
    /// transform made `coefficient × quantizer × idctTable` overflow Int
    /// inside the inverse DCT.
    @Test func oversizedQuantizationValuesAreRejected() {
        var data: [UInt8] = [0xFF, 0xD8]            // SOI
        data += [0xFF, 0xDB, 0x00, 0x85, 0x10]      // DQT, length 133, Pq=1 Tq=0
        data += [UInt8](repeating: 0xFF, count: 128)  // every value 65535
        data += [0xFF, 0xD9]                        // EOI
        #expect(throws: ImageError.self) {
            _ = try Image(data: Data(data), format: .jpeg)
        }
    }

    /// Ordinary 8-bit tables must still be accepted.
    @Test func eightBitQuantizationTablesAreAccepted() throws {
        let original = Image(width: 16, height: 16, fill: RGBA(red: 10, green: 120, blue: 240, alpha: 255))
        let encoded = try original.encoded(as: .jpeg)
        let decoded = try Image(data: encoded, format: .jpeg)
        #expect(decoded.width == 16)
        #expect(decoded.height == 16)
    }

    /// Each progressive scan walks every block of its components, and an
    /// EOB run covers 32767 blocks in two bytes, so decode time is scans ×
    /// blocks while file size grows only with scans. A 42 KB file with 200
    /// refinement scans over a 16-megapixel frame ran for minutes. Scans are
    /// now capped at libjpeg's own encoder limit of 100.
    @Test func progressiveScanCountIsBounded() throws {
        let allowed = Self.progressiveJPEG(side: 64, refinementScans: JPEGCodec.maximumScanCount - 2)
        let image = try Image(data: allowed)
        #expect(image.width == 64 && image.height == 64)
        let excessive = Self.progressiveJPEG(side: 64, refinementScans: JPEGCodec.maximumScanCount - 1)
        #expect(throws: ImageError.self) { try Image(data: excessive) }
    }

    /// A single-component progressive JPEG: a DC first scan, an AC first
    /// scan at Al = 1, then `refinementScans` AC refinement scans. Every
    /// entropy-coded byte is zero: the DC table maps code `0` to a zero
    /// difference and the AC table maps it to EOBRUN with a 14-bit suffix,
    /// so each scan is a handful of bytes however many blocks it covers.
    private static func progressiveJPEG(side: Int, refinementScans: Int) -> Data {
        func segment(_ marker: UInt8, _ payload: [UInt8]) -> [UInt8] {
            let length = payload.count + 2
            return [0xFF, marker, UInt8(length >> 8), UInt8(length & 0xFF)] + payload
        }
        let sideBytes = [UInt8(side >> 8), UInt8(side & 0xFF)]
        let blocks = (side / 8) * (side / 8)
        let bits: [UInt8] = [1] + [UInt8](repeating: 0, count: 15)
        var file: [UInt8] = [0xFF, 0xD8]
        file += segment(0xDB, [0] + [UInt8](repeating: 1, count: 64))
        file += segment(0xC2, [8] + sideBytes + sideBytes + [1, 1, 0x11, 0])
        file += segment(0xC4, [0x00] + bits + [0x00])
        file += segment(0xC4, [0x10] + bits + [0xE0])
        file += segment(0xDA, [1, 1, 0x00, 0, 0, 0x00]) + [UInt8](repeating: 0, count: blocks / 8 + 1)
        let acData = [UInt8](repeating: 0, count: blocks / 16383 * 2 + 4)
        file += segment(0xDA, [1, 1, 0x00, 1, 63, 0x01]) + acData
        for _ in 0..<refinementScans {
            file += segment(0xDA, [1, 1, 0x00, 1, 63, 0x10]) + acData
        }
        file += [0xFF, 0xD9]
        return Data(file)
    }

    // MARK: DEFLATE

    /// DEFLATE expands by up to about 1000:1, so the output window needs a
    /// ceiling of its own rather than growing until the caller checks the
    /// finished size.
    @Test func inflateHonoursItsOutputCeiling() {
        var writer = BitWriter()
        writer.writeBits(1, count: 1)  // BFINAL
        writer.writeBits(1, count: 2)  // fixed Huffman
        // Literal 'A' (0x41): fixed code 0x71 in 8 bits, stored MSB first.
        writer.writeCode(0x71, length: 8)
        // Then repeat the previous byte 258 at a time: length symbol 285 is
        // code 0b11000101 (8 bits), distance code 0 (5 bits) means distance 1.
        for _ in 0..<4000 {
            writer.writeCode(0xC5, length: 8)
            writer.writeCode(0x00, length: 5)
        }
        writer.writeCode(0x00, length: 7)  // end-of-block symbol 256
        let stream = writer.finish()

        #expect(throws: ImageError.self) {
            _ = try Inflate.decompressRaw(stream, maximumSize: 4096)
        }
        // The same stream is fine when the ceiling accommodates it.
        let full = try? Inflate.decompressRaw(stream, maximumSize: 4000 * 258 + 16)
        #expect(full?.count == 1 + 4000 * 258)
    }

    /// A PNG's raw size follows from its header, so inflate is told that
    /// exact figure and a stream claiming to expand past it is rejected
    /// without first allocating its way there.
    @Test func pngRoundTripsWithTheOutputCeilingInPlace() throws {
        var original = Image(width: 33, height: 17, fill: .transparent)
        for y in 0..<17 {
            for x in 0..<33 {
                original[x, y] = RGBA(red: UInt8(x * 7 % 256), green: UInt8(y * 13 % 256),
                                      blue: UInt8((x + y) % 256), alpha: 255)
            }
        }
        let decoded = try Image(data: try original.encoded(as: .png), format: .png)
        #expect(decoded.width == 33)
        #expect(decoded.height == 17)
        for y in 0..<17 {
            for x in 0..<33 {
                #expect(decoded[x, y] == original[x, y])
            }
        }
    }

    // MARK: AV1 table invariants

    /// `decodeBlock` rejects streams whose block size has no chroma
    /// equivalent, which is what keeps the plane geometry lookups in
    /// `planeTxSize`, `allZeroCtx` and the intra block-copy path from
    /// indexing with ss_size_lookup's BLOCK_INVALID sentinel. This pins the
    /// table shape that guard relies on.
    @Test func av1SubsampledSizeIsUndefinedForTallBlocksIn422() {
        // 4X8, 8X16, 16X32, 32X64, 64X128, 4X16, 8X32, 16X64.
        let tallerThanWide = [1, 4, 7, 10, 13, 16, 18, 20]
        for blockSize in tallerThanWide {
            // 4:2:2 is subX = 1, subY = 0.
            #expect(AV1Tables.subsampledSize[blockSize][1][0] < 0,
                    "block \(blockSize) should have no 4:2:2 chroma size")
            // 4:2:0 and 4:4:4 always have one.
            #expect(AV1Tables.subsampledSize[blockSize][1][1] >= 0)
            #expect(AV1Tables.subsampledSize[blockSize][0][0] >= 0)
        }
    }

    /// Every entry the decoder may reach after that guard has to be a valid
    /// index into the geometry tables.
    @Test func av1SubsampledSizesIndexTheGeometryTables() {
        for blockSize in AV1Tables.subsampledSize.indices {
            for subX in 0...1 {
                for subY in 0...1 {
                    let size = AV1Tables.subsampledSize[blockSize][subX][subY]
                    guard size >= 0 else { continue }
                    #expect(size < AV1Tables.blockWidth4.count)
                    #expect(size < AV1Tables.blockHeight4.count)
                    #expect(size < AV1Tables.maxTxSizeRect.count)
                }
            }
        }
    }

    // MARK: AV1 — OBU framing

    /// The LEB128 reader used to accept a ninth byte, so an OBU size could
    /// reach Int.max and `offset + size` overflowed before the range check
    /// compared it with the data. The spec's limit is eight bytes, and the
    /// comparison is now a subtraction that cannot overflow.
    @Test func av1OversizedOBULengthsAreRejected() {
        let nineByteSize: [UInt8] = [0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]
        #expect(throws: ImageError.self) { try AV1OBU.split(nineByteSize) }
        let eightByteSize: [UInt8] = [0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]
        #expect(throws: ImageError.self) { try AV1OBU.split(eightByteSize) }
        // A size field that fits is still honoured.
        let units = try? AV1OBU.split([0x0A, 0x02, 0xAB, 0xCD])
        #expect(units?.count == 1)
        #expect(units?.first?.payload == [0xAB, 0xCD])
    }

    #if os(macOS)
    /// The restoration-unit count rounds a plane's remainder into the last
    /// unit, so the last superblock can start beyond it. The spec writes the
    /// unit loop C-style, where that is a no-op; as a Swift range it trapped.
    /// 256-sample units on 64-sample superblocks reach it with a side of
    /// 321 (4:4:4) or, through the half-size chroma units, 322 (4:2:0) —
    /// ordinary encoder output, which is why this uses the real encoder.
    @Test(arguments: [(321, 512, "444"), (512, 322, "420")])
    func av1RestorationUnitsBeyondTheLastUnitAreSkipped(width: Int, height: Int, format: String) throws {
        guard let encoder = Self.bundledEncoderPath() else { return }

        // Noise keeps the encoder from turning restoration off.
        var source = Image(width: width, height: height)
        var state: UInt32 = 0x9E37_79B9
        for y in 0..<height {
            for x in 0..<width {
                state = state &* 1_664_525 &+ 1_013_904_223
                source[x, y] = RGBA(red: UInt8(state >> 24), green: UInt8(state >> 16 & 0xFF),
                                    blue: UInt8(state >> 8 & 0xFF))
            }
        }
        let directory = FileManager.default.temporaryDirectory
        let pngURL = directory.appendingPathComponent("OmniPixel-restoration-\(width)x\(height).png")
        let outputURL = directory.appendingPathComponent("OmniPixel-restoration-\(width)x\(height).avif")
        try source.encoded(as: .png).write(to: pngURL)
        try? FileManager.default.removeItem(at: outputURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: encoder)
        process.arguments = ["-s", "4", "-y", format, "-a", "enable-restoration=1", "-a", "sb-size=64",
                             pngURL.path, outputURL.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)

        let image = try Image(data: Data(contentsOf: outputURL))
        #expect(image.width == width)
        #expect(image.height == height)
    }

    private static func bundledEncoderPath() -> String? {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = root.appendingPathComponent("libavif/avifenc").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }
    #endif

    // MARK: SVG — wide canvases and the vector scene

    /// From 16385 on, the spacing between doubles exceeds the epsilon the
    /// span accumulator subtracts, so a fill reaching the right edge used to
    /// index one past the coverage row. The shipped intrinsic side limit of
    /// 16384 was safe by exactly one pixel; a requested width is not limited.
    @Test func wideCanvasesFillTheirLastColumn() throws {
        let document = svg(#"<svg xmlns="http://www.w3.org/2000/svg" width="20000" height="1"><rect width="20000" height="1"/></svg>"#)
        let image = try Image(svgData: document, width: 20000, height: 1)
        #expect(image.width == 20000)
        #expect(image[19_999, 0].alpha == 255)
        #expect(image[0, 0].alpha == 255)
    }

    /// `SVGVectorScene` does not go through the raster size clamp, and its
    /// finite check let a width like 1e30 reach `Int(_:)`.
    @Test(arguments: [
        #"<svg xmlns="http://www.w3.org/2000/svg" width="1e30" height="1"/>"#,
        #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1e300 1"/>"#,
        #"<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1e308"/>"#,
    ])
    func vectorSceneSurvivesHugeIntrinsicSizes(_ document: String) {
        do {
            _ = try SVGVectorScene(data: svg(document))
        } catch is ImageError {
            // Rejection is fine; a trap is not.
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    /// `max(.nan, 1)` is NaN, so the documented clamp did not clamp NaN.
    @Test func vectorSceneClampsANaNPrecision() throws {
        let document = svg(#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>"#)
        let scene = try SVGVectorScene(data: document, precision: .nan)
        #expect(scene.width == 10)
        #expect(!scene.elements.isEmpty)
    }

    // MARK: Operations

    /// Caller-supplied sizes used to reach `Int(_:)` and `width * height`
    /// unchecked; both now fail as `invalidDimensions` instead of trapping.
    @Test func scalingRejectsSizesBeyondTheBudget() throws {
        let image = Image(width: 1, height: 1)
        #expect(throws: ImageError.self) { try image.scaled(by: 1e30) }
        #expect(throws: ImageError.self) { try image.resized(toWidth: Int.max, height: 2) }
        #expect(throws: ImageError.self) { try image.resized(toWidth: 1 << 20, height: 1 << 20) }
        #expect(try image.scaled(by: 3).width == 3)
        #expect(try image.resized(toWidth: 2, height: 5).height == 5)
    }

    // MARK: HEIF grids

    /// A grid item used to reference one tile tens of thousands of times,
    /// and every tile was built and decoded before any geometry was checked.
    /// The layout is now bounded by the output size up front: a tile has to
    /// contribute at least one pixel, so a 256×256 grid for a 1×1 image is
    /// rejected after reading its eight-byte payload.
    @Test func gridLayoutsWithMoreTilesThanPixelsAreRejected() {
        // Version 0, 16-bit fields, rows − 1 = 255, columns − 1 = 255, 1×1.
        let payload: [UInt8] = [0, 0, 255, 255, 0, 1, 0, 1]
        #expect(throws: ImageError.self) { try HEIFGrid.parseLayout(payload, format: "test") }
        // The same layout for an output that can hold it is fine.
        let large: [UInt8] = [0, 0, 255, 255, 1, 0, 1, 0]
        let layout = try? HEIFGrid.parseLayout(large, format: "test")
        #expect(layout?.tileCount == 65536)
    }

    /// Oversized tiles are caught after the first one, before the rest are
    /// decoded: the last column and row may overhang the output by less
    /// than a tile, so the total tile area stays within four times the
    /// output area.
    @Test func gridTilesAreValidatedAfterTheFirstDecode() throws {
        // 2×2 tiles for a 4×4 output, but each tile is 8×8.
        let layout = try HEIFGrid.parseLayout([0, 0, 1, 1, 0, 4, 0, 4], format: "test")
        nonisolated(unsafe) var decodes = 0
        #expect(throws: ImageError.self) {
            try HEIFGrid.assemble(layout, format: "test") { _ in
                decodes += 1
                return Image(width: 8, height: 8)
            }
        }
        #expect(decodes == 1)
    }

    /// The composite itself: a 3×3 output from 2×2 tiles, each a solid
    /// colour, with the overhanging column and row cropped.
    @Test func gridTilesCompositeInRowMajorOrder() throws {
        let layout = try HEIFGrid.parseLayout([0, 0, 1, 1, 0, 3, 0, 3], format: "test")
        let colors: [RGBA] = [.black, .white, RGBA(red: 255, green: 0, blue: 0), RGBA(red: 0, green: 0, blue: 255)]
        let image = try HEIFGrid.assemble(layout, format: "test") { index in
            Image(width: 2, height: 2, fill: colors[index])
        }
        #expect(image.width == 3 && image.height == 3)
        #expect(image[0, 0] == colors[0] && image[1, 1] == colors[0])
        #expect(image[2, 0] == colors[1] && image[2, 1] == colors[1])
        #expect(image[0, 2] == colors[2] && image[1, 2] == colors[2])
        #expect(image[2, 2] == colors[3])
        // A tile of a different size is reported, not silently placed.
        #expect(throws: ImageError.self) {
            try HEIFGrid.assemble(layout, format: "test") { index in
                Image(width: 2, height: index == 3 ? 1 : 2)
            }
        }
    }
}
