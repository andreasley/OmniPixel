# OmniPixelFuzzer

Unattended fuzzing of every OmniPixel decoder, built to be started whenever the
machine is idle and stopped whenever it is wanted back. It keeps its place
between sessions, survives the bugs it finds, and leaves a readable account of
what it covered and what broke.

```sh
swift run -c release OmniPixelFuzzer                 # until Ctrl-C
swift run -c release OmniPixelFuzzer --hours 6       # until then, or Ctrl-C
swift run -c release OmniPixelFuzzer status          # what has been covered and found
```

Always `-c release`. `swift run` and Xcode's Run button both default to a debug
build, which decodes about ten times slower and starts far fewer threads (see
`FuzzMachine`); the tool warns when it finds itself in one. In Xcode, set the
`OmniPixelFuzzer` scheme's Run action to the Release configuration.

## What it does

The inputs come from the same `FuzzTarget`s as the `OmniPixelFuzzTests`
suites, so the two cover the same space — mutations of files written by the
library's own encoders, mutations of the repository's sample files for the
formats it only reads, arbitrary bytes, and PNGs whose container is intact
but whose contents are not. Every case is a pure function of the state's base
seed and an iteration number, which is what makes everything else possible:

- **Continuing.** The state directory (default `<repository>/.fuzz/`,
  `--state` to change it) holds a cursor per target, saved every few seconds.
  The next session starts where the last one stopped. Targets share *wall
  time*, each in proportion to its `timeShare` (equal, except that the sample
  target covers three decoders and gets three shares). Sharing by case count
  would let the sample target, whose cases cost thousands of BMP cases each,
  take the whole night and keep every shard inside it at once.

- **Surviving a finding.** Decoding happens in a worker process, because the
  bugs being hunted are traps and hangs, which end or wedge whatever process
  they occur in. Each shard writes its case to an in-flight file *before*
  decoding it. When the worker dies, the supervisor replays every in-flight
  case in a process of its own: the one that dies again is the culprit, the
  others were merely running at the time. The culprit is filed under
  `findings/crashes/` or `findings/hangs/` together with a `.log` holding the
  replay's output — the `Fatal error:` line, typically — its iteration goes
  on the skip list in `state.json`, and a fresh worker carries on. If none of
  the suspects reproduces the death alone, they are all kept under
  `findings/unconfirmed/`; a crash that needs company is still a crash.

- **Hangs and slow cases.** The supervisor reads the header of each in-flight
  file every few seconds. A shard whose case has not changed for `--stall`
  seconds (120 by default, in time the machine was awake, so a sleeping Mac
  is not a hang) is stuck; the worker is killed and the usual triage follows,
  with the same limit on each replay. The stalled case is the culprit by
  definition: if its replay also never returns it goes under
  `findings/hangs/`, and if it returns — a case that takes seconds alone and
  minutes with thirty neighbours paging — under `findings/slow/`, with both
  timings in the `.log`. Either way it is skipped, so it cannot stall the
  next worker in the same place. There is deliberately no shorter per-case
  timer: a busy machine makes everything slow, and nothing measured after a
  decode can report a decode that never returns.

- **Contract violations.** A decoder that returns an impossible image, or
  throws something other than `ImageError`, does not kill anything; the worker
  files it under `findings/violations/` and continues.

Progress goes to the terminal and to `fuzzer.log` in the state directory. One
Ctrl-C stops after the cases in flight (the cursor and totals are saved); a
second forces it. Xcode's Stop button sends SIGKILL instead, which cannot be
handled: the supervisor vanishes, the worker notices within a second that it
has been orphaned and stops cleanly, and at most the last few seconds of
cursor progress are lost. Should the worker be killed as well, the next start
tells an outside kill from a crash — the supervisor marks the deaths it
actually sees — and discards the interrupted cases after replaying them,
rather than filing them as unconfirmed.

## Reproducing a finding

```sh
swift run -c release OmniPixelFuzzer replay .fuzz/findings/crashes/<file>.case
swift run -c release OmniPixelFuzzer replay .fuzz/findings/hangs/        # a whole directory
```

`replay` decodes the recorded bytes in this process, on a thread with the same
stack size the shards use, and prints the verdict and timing. It is what the
supervisor runs during triage, and it is the thing to run under a debugger or
Instruments. The same file also works with the test suite:
`OMNIPIXEL_FUZZ_REPLAY=<file> swift test --filter FuzzReplay`.

A record is a short text header, a blank line, then the input verbatim —
`head` shows the header. Once the library is fixed, delete the iteration from
`skipped` in `state.json` (or the whole state directory to start over) so the
case runs again.

## Options

| Option | Effect |
| --- | --- |
| `--hours H`, `--minutes M` | Stop after this long. Default: until Ctrl-C. |
| `--state DIR` | State directory. Default `<repository>/.fuzz`. |
| `--shards N` | Decoding threads. Default: one per core in a release build. |
| `--targets a,b` | Only these targets; `--help` lists the names. |
| `--stall SECONDS` | One case taking this long counts as a hang. Default 120. |
| `--report SECONDS` | Seconds between progress lines. Default 60. |
| `--seed N` | Base seed for a *new* state directory; an existing one keeps its own. |

Three hooks exist for checking the machinery itself, not the library:
`--inject-crash target:iteration` traps at that case and
`--inject-hang target:iteration` never returns from it, in the worker and in
the replay alike; `--inject-slow target:iteration` never returns in the worker
only. A run with any of them should end with one filed finding under
`crashes/`, `hangs/` or `slow/`, one skipped iteration and a worker that went
on fuzzing.

## Layout of the state directory

```
.fuzz/
    state.json        seed, cursors, skip list, per-target totals
    fuzzer.log        every session's output, appended
    runs/run-*/       the live worker's in-flight, slowest and memory records;
                      clean runs are pruned at the next start
    findings/
        crashes/      confirmed: the case and the replay's output
        hangs/
        slow/         stalled a worker past --stall, but returned when replayed alone
        violations/
        unconfirmed/  in flight when a worker died, but fine on their own
```

## Throughput

Recording a case before decoding it must cost less than decoding it. The
in-flight file is memory-mapped and written with a `memcpy`: a `pwrite` per
case is a microsecond on one thread and seventy once thirty threads do it, as
the kernel serializes them, and `getrusage` for the peak-memory hint behaves
the same way, so that is only sampled after a decode slower than a
millisecond. With those two out of the way a 30-core machine gets through
close to a million cases a second; the per-target rates are in `status`.

The remaining limit on scaling is the library's own shared tables, whose
reference counts bounce between cores. A debug build makes that far worse,
which is why `FuzzMachine` caps an unoptimized run at two threads.

## Worth knowing

- A green night proves less than a green deterministic test. What it buys is
  that the covered space grows with every hour given to it, and that the
  cursor means no hour is spent twice.
- The sample-file target (`sample-mutation`) runs full AV1, HEVC and SVG
  decoders and gets three time shares. If `Samples/` is missing from the
  checkout the target is absent and `--help` does not list it. Its cases are
  the heavy ones — the first long run found a mutated SVG size that scaled the
  raster to the library's pixel cap, a gigabyte and five seconds per case,
  which is why SVG now caps document-chosen sizes at 64 MB and why the
  `slow/` kind exists.
- A target that accumulates twenty findings in one session is left out for the
  rest of that session, so one systematic bug does not spend the night in
  restart cycles; it is back at the next start.
- `swift package clean` does not touch the state directory, and neither does
  anything else in this tool except the pruning of clean `runs/`.
