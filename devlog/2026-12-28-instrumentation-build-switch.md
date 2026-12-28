# Build-time switch for the debug instrumentation

*Round date: 2026-12-28.*

## Goal

The debug-instrumentation family — the `--timing` stage clocks, the
RSS points, the memtrace live-set reports and big-alloc tracer, the
`--profile` sampling profiler, the fill tracer — was gated at *run
time* only: every probe compiled into every binary and checked a
global bool, the counting allocator was always mounted (an atomic
fetchAdd/fetchSub pair on every alloc/resize/free of the whole
process, even with the flags off), and a plain `jxltool encode`
could still write `/tmp/zjxl-mem.log` through the big-alloc tracer
(the ≥ 4 MiB call-site log inside the Counter is unconditional —
observed on a 2048×2048 encode with no flags at all). The goal of
this round: make the whole family *disableable at build time*, with
a guarantee that a disabled build contains none of it — no clocks,
no syscalls, no log files, no strings, no counters — and with the
codestreams bit-identical.

## What was done

### The switch mechanism: a root-declaration convention

The master switch lives in one place, `jxl-bits` `sys.zig`:

```zig
pub const instrumentation: bool = blk: {
    const root = @import("root");
    break :blk if (@hasDecl(root, "jxl_instrumentation"))
        root.jxl_instrumentation else true;
};
```

`@import("root")` resolves to the root module of the *final
compilation* — the same mechanism `std.Options` uses — so one
declaration decides for the whole module graph (the CLI, the lib
test compilation, every jxl-* package in between), with zero
build-graph plumbing: packages cannot import their consumers, but
every package can see the compilation root. Consumers opt out by
declaring `pub const jxl_instrumentation = false;` in their own
root file. Absent, the switch defaults to enabled — the historical
behavior, flags and all.

The repo's own builds wire it to a conventional build option:
`zig build -Dinstrumentation=false` (default `true`). The root
`build.zig` creates one options module and imports it into the four
roots that re-export it (CLI `main.zig`, `root.zig` for the test
compilation, `debug_dump.zig`, `bench_bitio.zig`); the option also
reaches the test step, so `zig build test -Dinstrumentation=false`
runs the suite over the folded form.

### The gating idiom: comptime leaders + a folded accessor

Two idioms, both language-level (not optimizer-dependent):

1. **Probe functions** (`stageStart`/`stageEnd`/`peakRssReport`/
   `timingRssPoint`/`printSplitStats`/`recordFillCall`/
   `dumpFillCall`, the `sys.zig` probes, `memtrace.report`) lead with
   `if (!sys.instrumentation) return …;` — a comptime-known
   condition, so in a disabled build the body is not analyzed at
   all: the format-string machinery, the syscalls, the log file
   paths never instantiate.

2. **Inline sites in hot loops** (the `if (timing)` stat counters
   and sub-phase timers of the split search, the lane-choice
   branches) go through an inline accessor:

   ```zig
   inline fn timingOn() bool {
       if (!sys.instrumentation) return false;
       return timing;
   }
   ```

   With the switch off the call is comptime `false`, so every
   `if (timingOn())` site folds away — verified at the assembly
   level (the counter globals are not even emitted), not merely by
   benchmark.

The runtime `--timing` flag keeps working exactly as before in
instrumented builds: the accessor ANDs the build switch with the
runtime flag, and the probe helpers keep their `if (!timing)`
second gate. Behavioral branches that *force a sequential form*
under `--timing` (the group-image lanes, the tokenization lanes,
the split-search lanes) now branch on `timingOn()`, so a lean build
always takes the parallel path — the same path an unflagged run
takes today.

### The CLI, the profiler, the counter

- `main.zig` re-exports the option as the root declaration and
  gates on it: a lean build rejects `--timing`/`--profile` with an
  explicit one-line error (`error: this build has the debug
  instrumentation compiled out…`, exit 1) instead of silently
  accepting a no-op flag.
- The `--profile` sampler is now additionally comptime-gated to
  Linux (it reads the Linux x86_64 sigframe's ucontext and drives
  ITIMER_PROF; `std.posix.Sigaction` does not exist on Windows).
  This also **fixes the default Windows build**, which had been
  broken since the profiler round (`d8466f3` does not compile for
  `-Dtarget=x86_64-windows-gnu` at `main.zig` — the same Sigaction
  error); on non-Linux targets `--profile` is rejected with a
  platform note.
- The counting allocator is not mounted at all in a lean build —
  `main` wires `init.gpa` straight through, so there is no
  per-allocation counting cost and no `memtrace.Counter` code in
  the binary (the Counter struct itself remains, unmounted and
  unreferenced, with its unit test intact).
- `memtrace.report` and the big-alloc tracer gate on the build
  switch too, so a lean build contains no path to
  `/tmp/zjxl-mem.log`. (The *runtime* behavior of instrumented
  builds is unchanged, including the pre-existing unconditional
  big-alloc log — a fidelity decision; see the notes below.)

### Scope of the edit

`modules/bits/src/sys.zig` (the switch + the probe stubs),
`modules/entropy/src/enc_ans.zig`, `modules/modular/src/stream.zig`,
`modules/modular/src/ma_encode.zig` (the ~40 converted sites),
`src/codec/encoder.zig`, `src/codec/memtrace.zig`, `src/main.zig`,
`src/root.zig`, `src/debug_dump.zig`, `src/bench_bitio.zig`, the
root `build.zig`. `jxl-headers`/`jxl-patches` carry no probes.

## Measurements

- **Tests**: 206/206 with the default build and 206/206 with
  `-Dinstrumentation=false` (the folded form); module standalone
  suites unchanged (bits 27, entropy 22, modular 66, headers 24,
  patches 11 — default-on there, per the root-decl convention).
- **Codestreams**: 14 encode modes (efforts 5/7/9/11, `-p`, `-R 1`,
  `-p -R 1`, group shifts 0/1/3, patches, `-d 1.0`, `-d 3.5
  --photon-noise 64`, progressive-AC lossy, colorspace) on a
  512×512 RGB corpus image: default-build and lean-build outputs
  byte-identical (cmp), as required.
- **Binary** (ReleaseFast, `-mcpu=baseline`): 14,196,760 →
  13,830,064 bytes (−366 KiB, −2.6%) — the entire instrumentation
  family plus its strings and debug info.
- **Airtight absence in the lean binary**: `strings`/`nm` find zero
  occurrences of `[timing]`, `[mem]`, `[profile]`, `[trace]`,
  `[rss-probe]`, `zjxl-mem.log`, `fill_dump.bin`, `peak-rss`, and
  zero `stat_*` / `fill_buckets` / `prof_*` / `live_bytes` /
  `live_allocs` / `rss_hwm` symbols (the instrumented binary has
  them all; the 3 clock/sigaction symbols that remain in both are
  std's own — vdso clock, crash-handler sigaction — not probes;
  the sys probes are inline raw syscalls).
- **Wall time** (shared 2-core VM, min of 3, so directional):
  2048×2048 effort-7 encode 6.08 s instrumented (idle flags) vs
  5.80 s lean — the always-mounted counting allocator's per-alloc
  atomics are the visible difference; the 512×512 case is inside
  run-to-run noise.
- **Windows**: `zig build -Dtarget=x86_64-windows-gnu` now compiles
  both ways (default and lean); before this round the default
  Windows build did not compile (see above).

## Research notes (measured and decided this round)

- **Per-package build options** (`b.option` in each module's
  `build.zig`, forwarded through `b.dependency`): rejected — five
  build files of plumbing to reach what `@import("root")` gives in
  one declaration, and it would still not cover downstream
  consumers of a single package (jxl-bits as a standalone
  dependency), which the root-decl convention covers for free.
- **Tie the default to the optimize mode** (instrumented in Debug,
  off in ReleaseFast): rejected — the profiling workflow of the
  recent rounds is ReleaseFast + `--timing` (every devlog benchmark
  since the split-phase rounds), and a mode-implicit switch would
  silently break it.
- **Keep the branches and rely on LLVM DCE** (only reject the
  flag): rejected for the hot-loop sites — a never-taken runtime
  branch on a mutable global is not a guarantee; the inline
  accessor makes the fold a language property (checked: the stat
  globals are not emitted in a lean build).
- **The unconditional big-alloc log**: the 2026-12-27 devlog
  documents the tracer as "`--timing` is on", but the code logs on
  every ≥ 4 MiB allocation of every instrumented run (confirmed on
  a 2048×2048 flag-less encode). Left as-is for instrumented builds
  — this round's contract is "build-time off", not a behavior
  change of instrumented builds — but a lean build is now
  guaranteed free of it. A follow-up may tie it to the runtime
  `enabled` flag.
