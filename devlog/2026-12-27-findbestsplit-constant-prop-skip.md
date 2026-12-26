# FindBestSplit: constant-property fill skip (bit-identical)

*Round date: 2026-12-27.*

## Goal

Cut lossless-encode CPU without touching one output byte. The split-phase
profile had shown the `collectExtraBitsIncrease` fill at ~65% of the
sequential encode, at the per-sample-RMW floor measured earlier — the one
remaining lever was the fill *volume*, and this round removes a fifth of
it for free.

## What was done

`propFillSweep` now exits early after its used-value histogram when every
sample of the node carries the **same property value**
(`first_used >= last_used`): the sweep loop below it would run zero
iterations (its split-candidate set is empty), so the 14 per-predictor
fill passes over the node's samples would only write rows that the sweep
and the cleanup then re-zero. The early return skips all of it — the
property's fill+sweep is pure waste in that state — and publishes the
(equal) bounds into the property scratch so the sequential fold's own
`first_used >= last_used` guard sees this node's bounds, not a stale pair
from an earlier node.

Correctness argument, made precise: for a constant property the sweep
executes no iterations, so `costs_l/costs_r/prop_value_used_count` of that
property are never read; the fill's rows are written and re-zeroed with no
observer; the fold skips the property exactly as before. The best-split
set — and therefore the tree and the whole bitstream — is untouched.

This is the common case, not an edge case: the static channel and group
properties head the property order and split early, and every descendant
of such a split is pure in that property; flat/palette regions make
non-static properties constant as well.

A `skipped_fill_iters` counter was added to the `split:` timing line to
keep the effect measurable.

## Measurements

7-image private corpus (8-bit photo/art RGB/RGBA, 0.14–8.7 MB), effort 7
default, ReleaseFast, 2-core box; images cited by sha256 prefix of the
source PNG. Output **byte-identical on all 7 images** (cmp per image) and
over a variant sweep on two of them (`#3(d985d99c)`, `#2(c66d1981)`:
efforts 5/9, `--nb-repeats 1`, `-p`, `-R 1`); `zig build test` 205/205.

Sequential profile (`--timing`, fill phase):

| image | fill iters before | skipped | share | fill ms before | after |
|---|---:|---:|---:|---:|---:|
| #4(11a5987e) | 6,524 M | 1,041 M | 16.0% | 23.4 s | 19.7 s |
| #6(95755fe1) | 9,684 M | 1,790 M | 18.5% | 34.5 s | 28.3 s |
| #3(d985d99c) | 2,760 M | 622 M | 22.6% | 9.9 s | 7.7 s |
| #1(c66d1981) | 126 M | 25 M | 19.5% | 0.5 s | 0.4 s |
| #2(c73843ee) | 358 M | 40 M | 11.1% | 1.3 s | 1.2 s |
| #7(573278cb) | 7,318 M | 1,672 M | 22.9% | 26.0 s | 20.1 s |
| #5(845a3c43) | 5,380 M | 1,299 M | 24.1% | 19.2 s | 14.7 s |
| **total** | **32,254 M** | **6,592 M** | **20.4%** | **114.8 s** | **92.0 s** |

(The per-image ordinal+prefix IDs follow the corpus tables of
docs/lossless-benchmarks.md.)

Wall time (default mode, no `--timing`, one A/B run of two ReleaseFast
binaries on the same machine, alternating order):

| image | before | after |
|---|---:|---:|
| #4(11a5987e) | 29.0 s | 26.5 s |
| #6(95755fe1) | 40.2 s | 35.1 s |
| #3(d985d99c) | 13.3 s | 12.3 s |
| #1(c66d1981) | 0.9 s | 0.8 s |
| #2(c73843ee) | 2.2 s | 2.2 s |
| #7(573278cb) | 32.5 s | 28.7 s |
| #5(845a3c43) | 25.3 s | 22.6 s |
| **total** | **143.4 s** | **127.2 s (−11.3%)** |

## Research notes

- The skip is the *free* slice of a broader idea (skipping properties that
  cannot win the node) — anything short of a single used value still has
  a live candidate split and must be filled; no other skip is provable
  without changing decisions.
- The stale-bounds pitfall (the fold reading the previous node's
  `first_used < last_used` pair from the shared property scratch) was hit
  in development as a hang: the fold then accumulated stale used-counts
  into `best.pos`. The fix (publishing the equal bounds before the early
  return) is what makes the skip safe with per-property scratch reused
  across nodes.
