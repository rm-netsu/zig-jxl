# --memtrace: memory tracing becomes its own flag

*Round date: 2026-12-28.*

## Goal

Memory tracing is a logically different class of instrumentation from
stage timing: the clocks answer "where does the time go", the memory
tracer "what is alive, and who allocated it". The codebase disagreed
with that taxonomy in two ways:

1. `--timing` enabled the whole `[mem]` family as a side effect
   (`memtrace.enabled` was set by the `--timing` branch in the CLI), so
   the two classes were toggled as one.
2. The big-alloc tracer was tied to *no* flag at all: the ≥ 4 MiB
   call-site log inside the counting allocator fired on every
   instrumented run (re-confirmed this round: a plain 2048×2048 encode
   with no flags grew `/tmp/zjxl-mem.log` with 7 `[mem] big alloc`
   lines) — while the 2026-12-27 devlog that introduced it had
   documented it as "`--timing` is on".

This round splits the classes along their natural seam and fixes the
tracer behavior: `--memtrace` is a separate CLI flag, `--timing` no
longer implies it, and nothing memory-tracing prints or logs unless
`--memtrace` is passed.

## What was done

- **`--memtrace` (CLI, encode command)**: parsed next to `--timing`,
  sets `memtrace.enabled` and nothing else; `--timing` now sets only
  `encoder.timing`. In a non-instrumented build the flag is rejected
  with the same one-line error shape as `--timing`/`--profile`
  (`build with -Dinstrumentation=true for --memtrace`, exit 1).
  The flags are independent: `--timing --memtrace` combines both
  profiles.
- **Big-alloc tracer behavior fix**: `Counter.alloc` gates the log on
  the runtime `enabled` flag in addition to the comptime
  `sys.instrumentation` term — the file `/tmp/zjxl-mem.log` now appears
  only when memory tracing is asked for. (The comptime term still
  short-circuits the whole branch, format machinery included, out of
  non-instrumented builds.)
- **Unchanged by design**: the counting allocator stays mounted in
  instrumented builds (the reports must be togglable per run, no
  rebuild), and the counters themselves stay unconditional — only the
  *logging* is flag-gated. The `[mem]` stage reports already gated on
  `enabled` internally (`memtrace.report`), so `--memtrace` alone —
  without `--timing` — produces the full live-set series at every
  stage boundary (`stageEndRss` calls `memtrace.report` under the
  comptime gate only).
- **Docs**: `docs/cli.md` gains the usage line and a `--memtrace`
  paragraph; the `--timing` paragraph keeps the clocks, sub-stages and
  the peak-RSS trace and drops the `[mem]` part. `memtrace.zig`'s
  module docs state the class split.

## The class taxonomy (made explicit)

| Family | Flag | Output |
| --- | --- | --- |
| stage clocks, sub-stage timers, `[timing] peak rss`, `[timing] rss at …` points, the `[rss-probe]` histogram line, the fill tracer, the forced sequential lanes | `--timing` | stderr |
| `[mem] live at …` live-set reports, `[mem] big alloc …` tracer | `--memtrace` | `/tmp/zjxl-mem.log` on Linux, stderr elsewhere |
| sampling CPU profiler | `--profile` | stderr |

The log channel itself is exclusively memtrace's: `bits.sys.logLine`
has exactly two callers, `memtrace.report` and the big-alloc tracer
(the RSS points and `[rss-probe]` print to stderr through
`std.debug`), so the flag split needs no channel plumbing.

## Measurements

Behavior matrix, instrumented build (ReleaseFast, `-mcpu=baseline`
box default), deterministic xorshift images:

- **flag-less 2048×2048 encode**: no `/tmp/zjxl-mem.log` created, 0
  `[timing]`/`[mem]` lines anywhere (before this round: the file grew
  with 7 big-alloc lines).
- **`--timing` (512×512)**: 38 `[timing]` stderr lines, no log file,
  0 `[mem]` lines.
- **`--memtrace` (512×512)**: 8 `[mem] live at …` lines in the log, 0
  `[timing]` lines.
- **`--memtrace` (2048×2048)**: 8 live-set + 7 big-alloc lines
  (18/24/16 MiB call sites).
- **`--timing --memtrace` (512×512)**: both, 38 stderr + 8 log lines.
- **Codestreams byte-identical** across all four flag combinations on
  both images (cmp; 2 unique sha256 over the 6 outputs — one per
  image), and the lean build's flag-less 2048 output is identical to
  the instrumented one.
- **Tests**: `zig build test` 206/206 (instrumented default).

## Research notes (measured and decided this round)

- **Why not also split the build-time switch per class** (a
  `-Dmemtrace`/`-Dtiming` pair next to `-Dinstrumentation`): the
  classes share one comptime folding machinery (the root-decl
  convention in `bits.sys`); the build switch answers "does dev
  instrumentation exist at all", the runtime flags answer "which
  profile does this run want". Every real lean-build consumer wants
  *neither* class, and a developer wanting one class simply passes
  one flag. Deferred until a real need appears.
- **Why a runtime bool for the tracer gate** (not a second comptime
  constant): the tracer must stay togglable per run; the comptime
  `sys.instrumentation` term keeps the branch out of lean builds
  regardless (comptime false short-circuits the `and`, so the format
  machinery is never analyzed there).
- **Why the RSS points stay with `--timing`**: they are stage-class
  measurements ("which stage raised the peak, when") printed to
  stderr among the other `[timing]` lines, not allocation-class
  tracing; moving them would break the peak-composition workflow of
  the 2026-12-27 round (`--timing` + `/tmp/zjxl-mem.log` was that
  round's combined harness, now spelled `--timing --memtrace`).
