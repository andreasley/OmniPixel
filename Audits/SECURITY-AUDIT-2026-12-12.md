# Trap audit, December 2026

A follow-up to the [August audit](SECURITY-AUDIT-2026-08-29.md), asking one
narrower question: is there any remaining code path where attacker-controlled
input makes a Swift runtime check fire — an out-of-range subscript, an
overflowing `+`/`-`/`*`, a `Double` that does not fit an `Int`, an inverted
`Range`, a failed force unwrap, a precondition — and so takes the process
down instead of throwing `ImageError`. Every decoder, the compression layer,
EXIF, and the public operations were read in full by nine independent
reviewers, each tracing every candidate expression back to the guard that
bounds it, or to the absence of one. Every surviving candidate was then
reproduced with a real input before it was counted.

Everything recorded here has been fixed. The regression tests are at the end
of `Tests/OmniPixelTests/HostileInputTests.swift`.

## Summary

**Six reachable traps, all in arithmetic the compiler cannot check for you.**
Four are reachable from file bytes or document content, two only from
caller-supplied arguments. None is in raw-pointer code; the August conclusion
that the unsafe regions are the safe part still holds. Three of the six are
the same shape — an `Int(_:)` or an `a + b` that is correct for every value
the spec allows but was never told what the spec allows — and the other three
are a C idiom and a floating-point idiom that do not survive translation to
Swift.

The most serious is not a hostile-input finding at all. The AV1 loop
restoration loop trapped on *conformant* streams of ordinary sizes, produced
by the bundled libaom encoder with default-looking settings. Real files of
that shape would have crashed any app using the decoder.

| Category | Found | Status |
| --- | --- | --- |
| Traps reachable from file or document content | 4 | fixed |
| Traps reachable from caller arguments | 2 | fixed |
| Memory or CPU amplification | 3 | fixed |
| Memory amplification, design-level | 1 | open, see below |

The August observation about build flags still applies: all of this is
contained to a trap only because the package builds without `-Ounchecked`.

## What was verified safe

The reviewers worked from a checklist of every construct that traps in Swift,
and recorded the guard that covers each candidate. The notes below are the
ones worth keeping, because they name invariants a future change could break.

- **HEVC, every file.** No findings. Safety rests on clipping at each
  consumer rather than validation in the parameter sets: `cb/cr_qp_offset`,
  `beta/tc_offset_div2` and `max_transform_hierarchy_depth_intra` are
  unbounded `se(v)`/`ue(v)` fields, and each lookup they feed clamps to its
  table (`chromaQPTable` after a 0…57 clip; `betaTable` with 52 entries
  after a 0…51 clip; `tcTable` with 54 after a 0…53 clip). Quadtree and
  transform-tree recursion are bounded by the CTB and transform size
  relations even when the SPS violates the spec's ordering constraints.
  Bit depths above 8 are accepted and decode to wrong values, as noted in
  August; nothing indexes or shifts by them.
- **AV1 reconstruction, transforms and loop filters.** No findings. Four
  upstream invariants keep these files in range and are not re-checked
  locally: `miRows`/`miCols` are even (deblocking's `rowIn | subY`, CDEF's
  `r + 1`); `transformSet` returns DCT-only for 64-sample sizes and no ADST
  at 32 (so `inverseADST` runs at n ≤ 4); `restorationSize` is never zero
  even for a plane whose restoration type is none (the unit-count division
  runs for every plane); and the tile decoder masks coefficients to 20 bits
  before dequantization.
- **AV1 symbol decoder and CDF adaptation.** `updateCDF` keeps every entry
  in 0…32768, so the `UInt16` conversions and the synthetic partition CDFs
  built from `(1 << 15) - psum` cannot go negative.
- **JPEG and EXIF.** No findings. Since `Image(data:)` runs the EXIF scanner
  on every file of every format, it was treated as the most exposed parser in
  the library: all offsets are checked against the converted `[UInt8]`, entry
  counts are capped at 512, sub-IFD recursion is exactly one level, and
  next-IFD pointers are never followed.
- **PNG, Inflate, Deflate.** No findings. `BitReader.peekBits` builds its
  mask as `(1 << count) - 1`, which would trap at `count ≥ 64`, but every
  caller passes a compile-time or table-bounded width of at most 16.
- **GIF, WebP, BMP, QOI, Netpbm.** No findings beyond the TIFF reservation
  below. GIF's minimum code size is restricted to 2…8, which is what keeps the
  LZW table reads bounded; BMP accepts only uncompressed 8/24/32-bit, so the
  bitfield-mask and RLE paths that are classic trap sites do not exist.
- **SVG everywhere except the two findings.** The code's `max(0, x)` and
  `min(1, x)` operand ordering is the NaN-safe direction throughout — Swift's
  `max(NaN, 1)` is NaN but `max(1, NaN)` is 1 — and the review depended on
  that in several places. It is worth knowing when editing.

## Reachable traps

### AV1 OBU size: `offset + size` overflowed before the bounds check

`AV1Bitstream.swift`, `AV1OBU.split`. The LEB128 reader accepted nine
continuation bytes, 63 value bits, so an OBU size field could decode to
`Int.max`. The guard `offset + size <= data.count` then overflowed on the
addition before the comparison ran. Ten bytes of item data suffice:
`0A FF FF FF FF FF FF FF FF 7F`.

Fixed twice over: the reader now stops at the spec's eight bytes, and the
guard compares as `size <= data.count - offset`, which cannot overflow. The
mutation fuzzer never produced eight consecutive `0xFF` bytes directly after
an OBU header, which is why this survived it.

### AV1 loop restoration: an inverted `Range` on conformant streams

`AV1TileDecoder.swift`, `readLoopRestoration`. The spec's `read_lr` computes
the restoration units a superblock covers as

```
unitRowStart = (r * rowScale + unitSize - 1) / unitSize
unitRowEnd   = min(unitRows, ((r + sbSize4) * rowScale + unitSize - 1) / unitSize)
for (unitRow = unitRowStart; unitRow < unitRowEnd; unitRow++) …
```

and `count_units_in_frame` rounds the plane's remainder into the last unit.
When the restoration unit is at least four superblocks wide, the last
superblock row or column can start beyond the nominal start of the last unit:
a 321-sample plane with 256-sample units has one unit, but the superblock at
row 320 computes `unitRowStart = 2`. In C the loop simply runs zero times.
In Swift, `2..<1` traps with "Range requires lowerBound <= upperBound".

This is not a hostile-input bug. With 64×64 superblocks and 256-sample units,
which libaom selects for any frame above 352×288, a side of 321…383 in 4:4:4
or 322…382 in 4:2:0 (through the half-size chroma units) triggers it. Three
files encoded with the bundled `avifenc` and `-a enable-restoration=1`
crashed the decoder: 512×321 and 321×512 in 4:4:4, 512×322 in 4:2:0. libaom's
own decoder has an explicit `rrow0 >= rrow1 → no units` check for exactly
this case.

Fixed by skipping both loops when start is not below end. The regression test
encodes fresh files with the bundled encoder, since the geometry depends on
the encoder's unit-size choice; it was confirmed to trap with the fix
reverted.

### SVG rasterizer: the span epsilon is absorbed on wide canvases

`SVGRasterizer.swift`, `accumulateSpan`. The August audit fixed this
function's low side: the `1e-12` subtracted from a span's end, to keep a span
ending exactly on a pixel boundary out of the next pixel, could select the
pixel *before* the start. The high side had the mirror-image problem. A fill
that reaches the right canvas edge has `clampedEnd == lastColumn + 1`
exactly, and for doubles in [16384, 32768) the spacing is 3.6e-12, so
`x - 1e-12` rounds straight back to `x` once `x ≥ 16385`. The end pixel then
equals `lastColumn + 1` and the write lands at `coverage[coverage.count]`.

The shipped `maxIntrinsicSideLength` of 16384 made the document-sized path
safe by exactly one pixel, which is luck, not design. A caller-supplied
`width:` has no such limit (`Image(svgData:width: 20000, height: 1)` with a
full-width rect crashes), and `SVGSizeLimits` explicitly invites raising the
default. Fixed by clamping the end pixel to `lastColumn`.

### SVG vector scene: unclamped `Int(_:)` on the intrinsic size

`SVGVectorScene.swift`. The public vector-scene initializer does not go
through `SVGCodec.pixelSize` and its floating-point clamps; it checked the
intrinsic size for finite and positive and then converted
`intrinsic.width * scale` with `Int(_:)`. `<svg width="1e30" height="1"/>`
is finite, positive, and traps. The device size only sets the curve
flattening tolerance, so it is now clamped to `Image.maxPixelCount` per side
before conversion.

The same function clamped `precision` as `min(max(precision, 1), 16)`, which
passes NaN straight through to the same `Int(_:)`. Caller-controlled only,
but the parameter is documented as clamped, so NaN now falls back to the
default.

## Caller-API traps

Not reachable from file content, but public entry points that promised to
throw and trapped instead.

- **`Image.scaled(by:)`** checked the factor for finite and positive, then
  converted `Double(width) * factor` with `Int(_:)`. A factor of 1e30 traps.
  The result is now checked against the pixel budget while still floating
  point.
- **`Image.resized(toWidth:height:)`** checked each dimension for positive
  and passed them to `Image(width:height:)`, whose `width * height`
  overflowed for `Int.max` by 2, and allocated without limit below that. The
  product is now computed with `multipliedReportingOverflow` and held to
  `Image.maxPixelCount`, throwing `invalidDimensions`.
- **`Image.init(width:height:)` and `init(width:height:pixels:)`** keep their
  preconditions — they are the documented contract — but the overflow case
  now fails that precondition with a message rather than an unlabeled
  arithmetic trap.

## Amplification

**TIFF reserved the full strip size before reading a strip byte.** The
August fix bounded the raster reservation but missed the two per-strip
decompressors (`unpackBits`, `TIFFLZW.decompress`), which reserved
`rows × rowBytes` up front. With `RowsPerStrip` absent the single strip is
the whole raster, up to 2 GB from a 150-byte header followed by a one-byte
strip. On macOS an untouched reservation is a virtual commit; under a
memory limit `malloc` fails and the runtime aborts. Both now share the raster
reservation's 1 MB cap.

**HEIF grids multiplied every budget by the tile count.** A `grid` item may
declare up to 256 × 256 tiles and reference the same coded item for every
one of them, and both the HEIC and the AVIF decoder built all 65536 tile
streams, decoded them all, and held every tile image before checking the
geometry. The per-item 256 MB cap and the output `maxPixelCount` did not
compose across tiles: a few kilobytes could demand tens of gigabytes. Fixed
in a shared `HEIFGrid` that both codecs now use. The layout is checked
against the output size before any tile is decoded — the spec's rule that
tiles overhang the output by less than one tile means a tile has to
contribute at least one pixel, so a grid cannot have more columns or rows
than the output has pixels — and the first tile is decoded alone so its size
can be checked against the same rule before the rest run. Tiles are built
and decoded on demand inside the concurrent loop and written straight into
the output, so the working set is the output image plus the tiles in flight,
and total tile area is under four times the output area.

**JPEG decode time grew with scans × blocks while file size grew only with
scans.** Every progressive scan walks the whole block grid of its
components — a refinement scan checks all 63 band coefficients of every
block even inside an EOB run, as the format requires — and an EOB run
covers 32767 blocks in two bytes, so a scan over a 16-megapixel frame fits
in about 40 bytes. Measured in a debug build: 20 refinement scans over a
4096×4096 single-component frame took 26 s, so the 42 KB file with 200
scans ran for minutes and the 125 KB file with 2000 scans would have run
for the better part of an hour. The marker loop now rejects a file with
more than 100 scans, which is libjpeg's own `MAX_SCANS` encoder limit (its
default progressive script uses ten) and the ceiling ImageMagick applies on
decode. The residual worst case — 100 scans over a budget-sized frame — is
about ten times a legitimate decode of that frame, which is the ordinary
"bounded is not small" position rather than an amplification.

### Left open

One finding is memory amplification whose fix is a representation change,
and was not made in this round:

- **HEVC transform block records.** Every transform unit, including those
  with no coded residual, is kept as a struct in `picture.transformBlocks`;
  at the pixel budget with 4×4 units that is on the order of 25 million
  structs from a comparatively small payload. Consistent with the August
  note that bounded is not the same as small.

## Residual risk

- **HEVC overlapping slices.** Two slices whose address ranges overlap can
  leave a CTB undecoded while the decoded-count check is satisfied. Today the
  region stays black and the mode grid keeps its −1 placeholder, which
  nothing in production indexes with. A future consumer of
  `lumaModeGrid` would trap; a per-CTB already-decoded check in
  `decodeSlice` would close it.
- **Spec ranges enforced by clipping, not validation.** Several HEVC and
  AV1 fields are accepted at any value and clamped where used. That is safe
  as long as every consumer clamps, which is an invariant spread across
  files rather than a check at the source.
- **`SVGSizeLimits.maxIntrinsicSideLength` is still 16384.** The rasterizer
  no longer depends on it, but the limit sat exactly on a floating-point
  cliff, and the next such cliff is at 32768, where the spacing doubles
  again. Any future epsilon in device-pixel space should be chosen relative
  to the coordinate's magnitude, or avoided.

## Notes for further fuzzing

What this round found, the fuzzer had not, and the reasons are instructive:

1. **Conformant inputs.** The restoration bug needs a valid stream of a
   particular size with a particular encoder choice. Mutation of a small
   corpus never changes a frame's dimensions and its restoration unit size
   coherently. A corpus built by sweeping the encoder across sizes would
   have caught it, and is cheap to generate with the bundled binary. *Done
   the same day:* `GeometrySweep` in `Tests/OmniPixelFuzzTests` encodes one
   side across every block and restoration-unit boundary from 1 to 513, in
   4:2:0, 4:2:2, 4:4:4 and monochrome with both superblock sizes for AVIF
   and in 4:2:0 for HEIC, and checks each decode against `avifdec` or
   ImageIO at 40 dB. The first run, 324 files, found no crash and no
   disagreement with the references once the test's own content was made
   size-independent. (A first version spanned a full-range gradient across
   the image, so a 3-pixel-wide file carried a chroma edge that nearest and
   bilinear upsampling reconstruct differently; those were test artifacts,
   not decoder findings, but worth noting for anyone comparing decoders:
   this library's AVIF path upsamples chroma with nearest sampling, its HEIC
   path bilinearly.)
2. **Specific byte patterns in length fields.** Eight `0xFF` bytes in a row
   at one exact position is an improbable mutation. A length-field-aware
   mutator that substitutes maximal LEB128/`ue(v)`/32-bit values where it
   recognizes them would reach this class directly. *Done the same day:*
   `FuzzMutation` gained two kinds. `interestingValue` writes an integer
   from the edges of the 8-, 16-, 32- and 64-bit ranges, optionally nudged
   by one, in a random width and byte order, or an eight- or nine-byte
   maximal LEB128 run — the exact shape of the OBU finding. `numericText`
   replaces a run of ASCII digits with a boundary spelling such as `1e30`,
   `1e309`, `NaN` or `9223372036854775808` — the shape of the vector-scene
   finding — which reaches SVG attributes, XML character references and
   Netpbm headers. Mutation targets now draw from nine kinds instead of
   seven, so seeds reported before this change replay a different input;
   recorded case files are unaffected. A nine-minute release session with
   the new kinds, 1.2 billion cases over the 13 targets, found nothing.
3. **Caller arguments.** The fuzzer drives `Image(data:)` only. The public
   surface — `svgData:width:height:`, `SVGVectorScene(data:precision:)`,
   `scaled(by:)`, `resized(toWidth:height:)`, `cropped(to:)` — has its own
   trap surface and would benefit from a target that pairs a corpus image
   with randomized arguments including NaN, infinities, `Int.max` and
   negative values.
