---
name: trap-audit-2026-12
description: Trap audit of 2026-12-12 found and fixed reachable crashes (AV1 LEB128 overflow, AV1 restoration range, SVG rasterizer >=16385 wide, SVGVectorScene Int conversion, Scaling API); documented in Audits/SECURITY-AUDIT-2026-12-12.md
metadata:
  type: project
---

On 2026-12-12 a follow-up trap audit (after Audits/SECURITY-AUDIT-2026-08-29.md) found, reproduced and fixed these (regression tests are at the end of Tests/OmniPixelTests/HostileInputTests.swift):

- AV1Bitstream.swift `AV1OBU.split`: `offset + size` overflows because `readLEB128` accepts 9 bytes (up to Int.max).
- AV1TileDecoder.swift `readLoopRestoration`: `unitRowStart..<unitRowEnd` traps when start > end; hit by real libaom output (e.g. 321x512 or 512x322 with 256-sample restoration units on 64x64 superblocks).
- SVGRasterizer.swift `accumulateSpan`: the 1e-12 epsilon is absorbed for canvases >= 16385 wide, indexing `coverage[count]`. Default `maxIntrinsicSideLength` of 16384 is safe by exactly one pixel; explicit `width:` arguments reach it.
- SVGVectorScene.swift: `Int((intrinsic.width * scale).rounded())` with no clamp.
- Scaling.swift: `scaled(by:)` unclamped `Int(Double)`, `resized(toWidth:height:)` unchecked `width * height` (caller API).

Reproducer AVIF files live in `.tmp.nobackup/trap/` (lr321w.avif, lr322_420.avif), made with the bundled `libavif/avifenc -a enable-restoration=1 -a sb-size=64`.

Also fixed the same day: HEIF grid fan-out (shared HEIFGrid helper used by HEIC and AVIF; layout bounded by output size, first tile decoded alone, rest composited on demand). Also added `GeometrySweep` (Tests/OmniPixelFuzzTests/EncoderGeometrySweepTests.swift): opt-in encoder sweep over 324 AVIF/HEIC geometries vs avifdec/ImageIO; first run clean. Also capped JPEG scans at 100 (JPEGCodec.maximumScanCount; 20 refinement scans over 16 MP = 26 s debug). Also added FuzzMutation.interestingValue/.numericText (boundary integers incl. 9-byte LEB128, boundary number text); 9-min release run of 1.2G cases found nothing. Still open: HEVC per-TU TransformBlock memory; fuzzer still lacks a public-argument target.

**Why:** the remaining open item is a representation change the user has not asked for yet.
**How to apply:** if asked to continue hardening, start from the "Left open" and "Notes for further fuzzing" sections of the December audit document.
