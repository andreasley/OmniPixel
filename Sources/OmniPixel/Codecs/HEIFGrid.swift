import Foundation

/// The `grid` derived image shared by HEIC and AVIF (ISO 23008-12 section
/// 6.6.2.3): a layout item declaring rows, columns and the output size, with
/// `dimg` references to equally sized coded tiles in row-major order.
///
/// The layout is validated against the output size before any tile is
/// decoded, and the tile size against both as soon as the first tile is
/// known, so the work a grid can demand is bounded by the output area rather
/// than by the tile count: a 256×256 grid of 8192×8192 tiles for a 1×1
/// output is rejected after reading eight bytes, not after decoding
/// 65536 frames.
enum HEIFGrid {
    struct Layout {
        let rows: Int
        let columns: Int
        let outputWidth: Int
        let outputHeight: Int

        var tileCount: Int { rows * columns }
    }

    /// Parses the grid item's payload: version, flags, rows − 1,
    /// columns − 1, then the output size as 16- or 32-bit fields.
    static func parseLayout(_ payload: [UInt8], format: String) throws -> Layout {
        guard payload.count >= 8 else {
            throw ImageError.invalidData(reason: "Corrupt \(format) grid configuration")
        }
        let rows = Int(payload[2]) + 1
        let columns = Int(payload[3]) + 1
        let fieldSize = payload[1] & 1 == 1 ? 4 : 2
        guard payload.count >= 4 + 2 * fieldSize else {
            throw ImageError.invalidData(reason: "Corrupt \(format) grid configuration")
        }
        func dimension(at offset: Int) -> Int {
            var value = 0
            for i in 0..<fieldSize {
                value = value << 8 | Int(payload[offset + i])
            }
            return value
        }
        let outputWidth = dimension(at: 4)
        let outputHeight = dimension(at: 4 + fieldSize)
        let (pixelCount, overflow) = outputWidth.multipliedReportingOverflow(by: outputHeight)
        guard outputWidth > 0, outputHeight > 0, !overflow, pixelCount <= Image.maxPixelCount else {
            throw ImageError.invalidData(reason: "Invalid \(format) grid dimensions")
        }
        // Tiles may overhang the output only in the last row and column, and
        // by less than one tile (6.6.2.3.1), so every tile contributes at
        // least one pixel and the layout cannot have more columns or rows
        // than the output has pixels. Checked here because it bounds the
        // tile count by the output area before a single tile is decoded.
        guard columns <= outputWidth, rows <= outputHeight else {
            throw ImageError.invalidData(reason: "\(format) grid has more tiles than pixels")
        }
        return Layout(rows: rows, columns: columns, outputWidth: outputWidth, outputHeight: outputHeight)
    }

    /// Decodes the tiles and composites them at the output size.
    ///
    /// The first tile is decoded alone to learn the tile size, which is
    /// checked against the layout before the rest are decoded concurrently
    /// and written straight into the output, so a grid never holds more than
    /// the output image plus the tiles in flight. `decodeTile` is called at
    /// most once per index and may run on any thread.
    static func assemble(
        _ layout: Layout, format: String,
        decodeTile: @Sendable (Int) throws -> Image
    ) throws -> Image {
        let first = try decodeTile(0)
        let tileWidth = first.width
        let tileHeight = first.height
        // Tiles cover the output, and the last column and row overhang it by
        // less than a tile. Together with the layout check this bounds the
        // total tile area to under four times the output area. Both sides
        // are at most 2^28 here, so the products cannot overflow.
        guard layout.columns * tileWidth >= layout.outputWidth,
              layout.rows * tileHeight >= layout.outputHeight else {
            throw ImageError.invalidData(reason: "\(format) grid tiles don't cover the image")
        }
        guard (layout.columns - 1) * tileWidth < layout.outputWidth,
              (layout.rows - 1) * tileHeight < layout.outputHeight else {
            throw ImageError.invalidData(reason: "\(format) grid tiles extend beyond the image")
        }

        var pixels = [RGBA](repeating: .black, count: layout.outputWidth * layout.outputHeight)
        var failures = [Error?](repeating: nil, count: layout.tileCount)
        pixels.withUnsafeMutableBufferPointer { pixelBuffer in
            failures.withUnsafeMutableBufferPointer { failureBuffer in
                nonisolated(unsafe) let output = pixelBuffer
                nonisolated(unsafe) let errors = failureBuffer
                // Each tile writes a disjoint rectangle of the output, so
                // the concurrent writes cannot overlap.
                @Sendable func place(_ tile: Image, at index: Int) {
                    guard tile.width == tileWidth, tile.height == tileHeight else {
                        errors[index] = ImageError.invalidData(reason: "\(format) grid tiles have inconsistent sizes")
                        return
                    }
                    let originX = (index % layout.columns) * tileWidth
                    let originY = (index / layout.columns) * tileHeight
                    let copyWidth = min(tileWidth, layout.outputWidth - originX)
                    let copyHeight = min(tileHeight, layout.outputHeight - originY)
                    tile.pixels.withUnsafeBufferPointer { source in
                        for y in 0..<copyHeight {
                            let destination = (originY + y) * layout.outputWidth + originX
                            for x in 0..<copyWidth {
                                output[destination + x] = source[y * tileWidth + x]
                            }
                        }
                    }
                }
                place(first, at: 0)
                DispatchQueue.concurrentPerform(iterations: layout.tileCount - 1) { iteration in
                    let index = iteration + 1
                    do {
                        place(try decodeTile(index), at: index)
                    } catch {
                        errors[index] = error
                    }
                }
            }
        }
        if let failure = failures.first(where: { $0 != nil }), let error = failure {
            throw error
        }
        return Image(width: layout.outputWidth, height: layout.outputHeight, pixels: pixels)
    }
}
