# OmniPixelFuzzTests

Hostile and exhaustive input testing, kept apart from `OmniPixelTests` so the
everyday suite stays quick.

Three kinds of test live here, and they answer different questions:

- **`PNGConformance`** — does the decoder read the format *correctly*? Every
  colour type paired with every bit depth the spec allows it, all five row
  filters, both interlace modes, and sizes that straddle byte boundaries. The
  fixtures come from `PNGBuilder`, which implements the spec independently of
  `PNGCodec`, so a misreading mirrored in the decoder cannot hide behind a
  matching mistake in the fixture. Runs by default: deterministic, under a
  second.

- **`FuzzDecoders`** — does the decoder *survive* bad input? Corrupted files
  are fed to every decoder. The library's contract is to reject bad data by
  throwing, so a trap — an array bounds check, an arithmetic overflow, a failed
  precondition — aborts the whole process and shows up as a crashed run rather
  than a failed expectation. That matters because much of the decoding hot path
  works through raw pointers, where the compiler cannot check the arithmetic.
  Skipped by default.

- **`GeometrySweep`** — does the decoder survive, and agree with a reference
  on, *conformant* streams of awkward sizes? Mutation never changes a frame's
  dimensions and its coding parameters coherently, so a bug that needs a
  particular geometry — the one found in the December 2026 audit needed a
  321-sample plane with 256-sample restoration units — only shows up with
  real encoder output of that shape. One side is swept across the 4/8/16/64/
  128-sample block boundaries and the 64/128/256-sample restoration units,
  in every chroma format the encoders offer. AVIF comes from the bundled
  `libavif/avifenc` and is compared with `avifdec`; HEIC comes from ImageIO
  and is compared with ImageIO's decode. A few hundred encodes take over a
  minute, so it is skipped by default like the fuzz suites; it skips silently
  where an encoder is unavailable.

The input generators, the mutations, the corpus and the on-disk case records
live in the `OmniPixelFuzzing` module (`Sources/OmniPixelFuzzing`), shared with
the **OmniPixelFuzzer** executable — the tool for sessions measured in hours
rather than seconds, which keeps its place between runs and survives the bugs
it finds. See `Sources/OmniPixelFuzzer/README.md`. What is in this directory
is the Swift Testing side: when the suites run, how much they do, and how a
verdict becomes an expectation.

One parameterized test runs every `FuzzTarget` — a mutation target per format
the library encodes, the sample files for the formats it only decodes,
arbitrary bytes, and three PNG targets that keep the container well-formed
and corrupt what is inside it — split into one shard per core.

## Running the fuzz suites

```sh
swift test --filter Fuzz                        # a few seconds per case
swift test --filter GeometrySweep               # the encoder geometry sweep, about a minute
OMNIPIXEL_FUZZ_ITERATIONS=200000 swift test --filter Fuzz    # a longer session
swift run -c release OmniPixelFuzzer --hours 6               # a long one
```

In Xcode, add a test plan that sets `OMNIPIXEL_FUZZ=1` in its environment;
Xcode selects tests without passing a filter this process can see, so the
variable is the reliable switch there. The suites are tagged `.fuzz`, so a test
plan can also include or exclude them as a group.

| Variable | Effect |
| --- | --- |
| `OMNIPIXEL_FUZZ` | Enables the fuzz suites regardless of how tests were selected. |
| `OMNIPIXEL_FUZZ_ITERATIONS` | Cases per test (default 5000), split across one shard per CPU core. |
| `OMNIPIXEL_FUZZ_SEED` | Base seed; replays a reported failure exactly. |
| `OMNIPIXEL_FUZZ_MINUTES` | Time limit per test. Defaults to `max(30, iterations / 100)`, so raising the budget does not fail the run. |
| `OMNIPIXEL_FUZZ_SHARDS` | Parallel shards per test. Defaults to one per core (two in debug builds). |
| `OMNIPIXEL_FUZZ_RECORD` | Where the case records go (see below). Defaults to `.build/fuzz/`; `0` turns recording off. |
| `OMNIPIXEL_FUZZ_REPLAY` | A recorded case file, or a directory of them, for the `FuzzReplay` suite to decode. |

## Reproducing a failure

Every case derives its own seed from the base seed and its index, and a failure
message reports that seed. Setting `OMNIPIXEL_FUZZ_SEED` to it replays the run.

A crash gives no message, because the process is gone. The same goes for a
decoder that loops instead of rejecting, or one that allocates until the system
kills the process: the suite time limit cannot name the case, and a dead process
cannot print one. So every shard writes each input to disk *before* decoding it,
and removes the file only once it has finished all of its cases. Each run gets
its own directory:

```
.build/fuzz/run-2026-11-30T14-05-33-12345/
    in-flight/   one file per shard still mid-decode — empty after a clean run
    slowest/     the slowest decode of each shard
    memory/      the decode during which the process's peak memory grew the most
```

After a run died, `in-flight/` holds the suspects: at most one per shard, and
the file with the oldest modification time (`ls -lt`) is the shard that stopped
making progress while the others carried on. Feed the whole directory, or a
single file, back to the decoder:

```sh
OMNIPIXEL_FUZZ_REPLAY=.build/fuzz/run-*/in-flight swift test --filter FuzzReplay
```

`FuzzReplay` runs one test case per file, with no time limit, so the one that
never returns is named in the output and can be paused under the debugger or
profiled in Instruments. The replay reports how long each decode took and
whether it was accepted, and `#expect`s the usual contract. It only needs the
file: unlike a seed, the recorded bytes stay valid after the corpus, an
encoder or the set of mutations changes. (The mutation set last changed in
December 2026, when boundary integers and boundary number spellings were
added — the shapes behind that month's LEB128 and `Int(Double)` findings —
so seeds reported before then no longer replay the same input.)

A record is a few header lines, a blank line, then the input verbatim —
`head` shows the header:

```
OmniPixel fuzz case
label: png mutation
shard: 3
replay: OMNIPIXEL_FUZZ_REPLAY=<this file> swift test --filter FuzzReplay
seed: 9871234
bytes: 2847
```

The `slowest/` and `memory/` records survive clean runs too, as hints for cases
that do return but should not cost what they cost — a decoder that is merely
quadratic rather than stuck. Peak memory is a process-wide figure, sampled only
after decodes slower than a millisecond, so with concurrent shards the growth
can be credited to a neighbour; treat it as a lead to replay, not a verdict.
Directories of runs that finished cleanly are pruned the next time the suites
start; directories with anything still in flight are kept until you delete them.

Recording is a `memcpy` into a memory-mapped file, a few hundred nanoseconds
with no system call — a `pwrite` per case serializes across threads and costs
more than the decode once many shards run. The in-flight file is therefore
preallocated and its tail past the `bytes:` count is stale; the `slowest/`,
`memory/` and replayed copies are exact. `OMNIPIXEL_FUZZ_RECORD=0` turns
recording off; a path sends the records somewhere other than `.build/fuzz/`.

## Worth knowing

- Each test splits its iterations into one shard per CPU core, run as parallel
  test cases — Swift Testing's pool is exactly core-wide, so this saturates the
  machine without oversubscribing it. The shards stride the same global
  iteration indices whatever the core count, so the cases a run covers, and
  what a reported seed means, are identical on every machine.

- Run the suites under AddressSanitizer from time to time. Swift's bounds checks
  do not cover raw pointer arithmetic, and the decoders use plenty of it:

  ```sh
  OMNIPIXEL_FUZZ=1 ASAN_OPTIONS=detect_leaks=0 swift test --sanitize=address --filter Fuzz
  ```

  Use SwiftPM's own `--sanitize` flag, not `-Xswiftc -sanitize=address`: the
  latter leaves the runtime to be loaded by `dlopen`, which macOS refuses. In
  Xcode, the scheme's Diagnostics tab has the same switch. Expect the run to be
  tens of times slower.

- The corpus is generated, not checked in: seeds come from the library's own
  encoders, plus the repository's `Samples/` directory for the formats that are
  decode-only (AVIF, HEIC, SVG).

- The time limit is advisory. Swift Testing records an issue when it expires but
  cannot interrupt a synchronous test body, so a decoder genuinely stuck in a
  loop will log the issue and then keep the run wedged; a job timeout is what
  actually stops it. The limit scales with the budget precisely so that a long
  deliberate run does not trip it — if you see it fire, check the iteration
  count before suspecting the library, then look in `in-flight/`.

- There is deliberately no per-case timer that *fails* a case. A decoder stuck
  in a loop never returns, so nothing measured after a decode can report it,
  and a wall-clock threshold would fire spuriously whenever the machine is
  busy — which is exactly when a long fuzz session runs. The `slowest/` record
  is the compromise: it measures after the fact and only reports, never fails.

- Cost per case varies enormously by format. Decoding a mutated BMP is
  microseconds; a mutated AVIF or HEIC runs a full AV1 or HEVC decoder, which is
  why the `sample-mutation` target gets a tenth of the budget. Keep input
  *generation* out of the loop: seeds are encoded once and reused, since
  encoding a PNG costs far more than decoding the corrupted result.

- These are randomized tests, so a green run proves less than a green
  deterministic one. What they buy is that the space they cover grows with the
  time you give them.
