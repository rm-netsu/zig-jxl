# Instrumentation off by default

*Round date: 2026-12-28.*

## Goal

The build switch (this morning's round,
`2026-12-28-instrumentation-build-switch.md`) made the debug
instrumentation family *disableable* at build time but kept it enabled
by default — the historical behavior, for fidelity. This round flips
the default: **a plain build of anything is the lean form**, at every
level — the repo's own CLI and test compilation, a jxl-* module's
standalone build, and a downstream consumer's build. Instrumentation
becomes opt-in everywhere; when compiled in, the flags (`--timing`,
`--memtrace`, `--profile`) behave exactly as documented in the
memtrace-flag round earlier today.

## What was done

Two one-constant flips, plus the docs that stated the old default:

- **`-Dinstrumentation` (root `build.zig`)**: `orelse false`; the
  option help now reads "(default: false)". `zig build` produces the
  lean CLI; `zig build -Dinstrumentation=true` the instrumented one;
  `zig build test` runs the suite over the folded form by default
  (`-Dinstrumentation=true` for the instrumented form).
- **The root-declaration convention (`bits.sys`)**: absent → false.
  A downstream consumer who declares nothing now gets the lean form of
  every jxl-* package; opting in is one line,
  `pub const jxl_instrumentation = true;` in the consumer's root
  (`= false;` remains accepted and identical to absent). The
  declaration stays authoritative in both directions when present —
  only the absent case flipped.
- **Docs**: README build block (`-Dinstrumentation=true` is now the
  line worth showing; a plain build is already lean),
  `docs/cli.md`'s build-time-switch paragraph, and the
  jxl-bits README master-switch section.

Nothing else changes: the comptime-folding machinery, the flags'
runtime semantics, and the byte-identity guarantee are the morning
round's, already verified.

## Consequences of the new default

- A plain ReleaseFast `jxltool` is 13,973,552 bytes vs 14,338,152
  instrumented (−364,600, −2.5%) — and carries no clocks, no log
  paths, no counting allocator, no per-alloc atomics.
- The recent profiling workflow (ReleaseFast + `--timing`/`--memtrace`)
  now needs `-Dinstrumentation=true` on the *build* line, then the
  runtime flags as before. The pre-flip devlogs' bare `zig build`
  command lines are historical (they were written against
  default-on).
- Module standalone `zig build test` runs (bits, entropy, modular,
  headers, patches) exercise the folded form now, same as the repo's
  own test step.

## Measurements

- **Tests**: 206/206 default (folded) and 206/206
  `-Dinstrumentation=true`; module standalone suites green with the
  new root-decl default (bits 27, entropy 22, modular 66, headers 24,
  patches 11).
- **Behavior, default build**: `--timing`/`--memtrace`/`--profile`
  each rejected with the one-line
  `build with -Dinstrumentation=true for <flag>` error (exit 1); a
  flag-less 2048×2048 encode writes no `/tmp/zjxl-mem.log`; the output
  is byte-identical (cmp) to the instrumented build's.
- **Instrumented build sanity**: `--memtrace` produces the 8-line
  live-set series, `--timing` the 38-line stage report (512×512).
- **Airtight lean binary** (ReleaseFast): zero occurrences of the
  strings `[timing]`, `[mem]`, `[profile]`, `[trace]`, `[rss-probe]`,
  `zjxl-mem.log`, `fill_dump.bin`, `peak-rss`, `big alloc`, and zero
  `live_bytes`/`live_allocs`/`rss_hwm`/`fill_buckets`/`prof_samples`/
  `stat_*` symbols — all present in the instrumented binary
  (5/2/1/4/1/1/2/1/1 strings, 14 `stat_*` symbols).
- **Windows**: `-Dtarget=x86_64-windows-gnu` compiles both ways
  (default and `-Dinstrumentation=true`).

## Research notes (decided this round)

- **Why flip the root-decl default too, not just the build option**:
  "disabled by default" must mean the same at every level, otherwise a
  downstream consumer who declares nothing still ships the counting
  allocator's per-alloc atomics and the `/tmp` log paths — and the
  module standalone builds (which have no build option at all) would
  have stayed instrumented. Absence is the safe form; that is the
  convention's whole point.
- **Considered**: keep the root-decl default on and let `main.zig`'s
  wiring pass false — rejected: the library's lean-by-default property
  must not depend on the CLI front-end's wiring (library consumers
  and module builds don't go through it).
- **Tie to optimize mode** (on in Debug, off in ReleaseFast): still
  rejected — same reason as the morning round (the profiling workflow
  is ReleaseFast + flags; a mode-implicit switch would silently break
  it, and now that lean is the default, the explicitness concern is
  gone anyway: an instrumented build is always a deliberate act).
