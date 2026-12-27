# `--profile`: sampling CPU profiler for the encode path

*Round date: 2026-12-27.*

## Goal

The lossless path had per-stage wall timers (`--timing`) and a live-set
tracer (`memtrace`), but no way to attribute CPU *within* a stage —
the split-phase sub-timers cover FindBestSplit's own phases, yet the
row-derivation round of the same day started from the observation that
a whole-stage profile was needed to see where the remaining cycles go
(the fill at 75% of all samples, the rows phase at 9.3%). This adds
the missing tool: a sampling profiler over the whole encode.

## What was done

`jxltool encode ... --profile` now installs a SIGPROF handler and a
1 kHz ITIMER_PROF timer before the input is opened, records the
sampled instruction pointers into a 2^20-slot ring, and prints an
address histogram (counts >= 0.2% of samples) to stderr after the
encode. Symbolization is offline:

```
jxltool encode in.png out.jxl --profile 2>prof.txt
grep '\[profile\]' prof.txt | awk 'NR>1 {print $2, $3}' \
  | sort -rn | head -40 \
  | while read c a; do addr2line -e zig-out/bin/jxltool -f -C 0x$a; done
```

Implementation notes:

- ITIMER_PROF counts executed cycles on behalf of the process (both
  threads), so lane threads are attributed correctly.
- The Linux x86_64 sigframe's `ucontext` is read directly from the
  `?*anyopaque` context argument (`gregs[REG_RIP]` at word 21 of the
  context pointer); std.posix 0.16 does not model ucontext.
- The setitimer(2) call uses a hand-rolled `struct itimerval` (kernel
  layout: interval first) via the raw syscall for the same reason.
- The handler only writes to the preallocated ring (no allocation, no
  locks), and the timer is stopped before the histogram is sorted.
- The flag composes with `--timing`; a future round may gate the
  sub-phase timers on it more cheaply.

## Validation

Smoke-tested on the full corpus (profiles of `#1(c66d1981)` through
`#6(95755fe1)`); with the flag off, the encode path is untouched —
outputs byte-identical (the flag parse adds one branch).
