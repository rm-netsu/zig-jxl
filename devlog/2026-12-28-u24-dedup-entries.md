# u24 dedup-table entries

*Round date: 2026-12-28.*

## Goal

Shave the lossless path's peak RAM — set by the tree-training gather
phase (stream planes + training columns + the dedup table coexist at
that moment) — without changing one output byte.

## What was done

The gather-phase deduplication table is a power-of-two-sized block of
sample-id entries (`ceilLog2(total x 1.5)` slots, 64 MiB at 2^24 on
the reference photo). Its entries are now packed 3 bytes wide (u24
little-endian in a byte array) while distinct-sample ids stay below
2^24, widening to u32 in place the first time an id would not fit
(`dedupMaybeWiden`: same table size, same hash positions, same stored
ids and unused slots — only the entry representation changes, so the
merge semantics are untouched; the widen needs images with more than
16.7M distinct training samples, unreachable for any realistic input
and asserted cold). The unused sentinel is `0xFFFFFF` narrow /
`0xFFFFFFFF` wide; a `0xFF` byte fill marks unused slots in both
widths, so `initTable`'s rehash memset is width-agnostic.

The hash positions (`hash1`/`hash2`, the `addSample` fast path's
inlined folds) are computed from the entry COUNT (`items.len /
entry_width`), never the byte length; all reads/writes go through the
`dedupEntryAt`/`dedupSetEntry` accessors (branch on `dedup_wide`,
little-endian int reads — ~free next to the hash folds they sit in).

## Why not smaller / why not re-size

The table's SIZE cannot change: which of the two probe slots an id
lands in depends on the size mask, and a failed insert (both slots
occupied) means a later equal sample will not merge — so the size
sequence is part of the merge semantics and through them of the
trained tree and the bitstream (libjxl behaves the same). The entry
WIDTH, in contrast, is pure representation — that is what this change
narrows. A u16 form was rejected: distinct counts pass 65K well before
the tables get interesting.

## Measurements

7-image corpus, effort 7 default, ReleaseFast, wait4 ru_maxrss:

- `#6(95755fe1)` (2^24 slots): gather-phase table 64.0 -> 48.0 MiB,
  peak RSS 268.4 -> 251.9 MiB (**−16.5 MiB, −6.1%**).
- `#1(11a5987e)` (2^23 slots): −8 MiB, peak 213 -> 205 MiB.
- The rest scale the same way with their table size; every image's
  output bytes are identical (see Validation).

The gather-phase CPU cost of the 3-byte accessors is within noise
(the hash fold dominates the probe).

## Validation

- `zig build test`: 206/206.
- 56 mode-combinations over all 7 corpus images (default, `-e 5/8/9`,
  `-p`, `--responsive 1`, `--patches 1`, `--nb-repeats 1`,
  `--group-order 1`): byte-identical to the previous build.
