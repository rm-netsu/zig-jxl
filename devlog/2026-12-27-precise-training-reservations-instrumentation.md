# Training-column reservations + split sub-phase instrumentation

*Round date: 2026-12-27. Follow-up to the constant-property fill skip
(`devlog/2026-12-27-findbestsplit-constant-prop-skip.md`, same day).*

## Goal

Two things: cut the training storage's reservation slack out of the
gather-phase peak (the process peak on the big images), and pin down the
split profile's remaining sub-phases so the next rounds have numbers
instead of guesses.

## What was done

1. **Precise training-column reservations.** `prepareForSamples` reserved
   each column with `ensureUnusedCapacity`, whose growth policy rounds up
   to ~1.5x: on the reference photo the column set measured **146 MiB of
   capacity for 132 MiB of rows** — 14 MiB of slack held through the whole
   gather. The reservations are now `ensureTotalCapacityPrecise`
   (the `sample_counts` column, which previously grew by appends only, is
   reserved precisely too). The estimate (`fraction × w×h + 64` per
   channel) sits well above the appended distinct rows in practice
   (dedup merges ~30% of the sampled pixels; the sample-gate RNG
   fluctuation is ±0.1% of the estimate), so no growth realloc runs; if a
   channel ever overshoots, the ordinary append growth still covers it.
2. **Split sub-phase timers** (`--timing`): `maxscan/rows/fold/splitpart`
   now print in the `split:` line, alongside the existing fill/sweep/hist
   accounting — the node-preamble costs (the 14-predictor max-scan and
   the per-predictor histogram rows) were previously only inferable as a
   remainder.
3. **Gather-phase RSS points + the training-storage line**:
   `rss at train:gather_end/split_end` (current RSS, /proc/self/statm)
   and `train:samples: distinct=… columns=…MiB dedup=…MiB` — the
   peak-composition evidence this round's conclusion rests on.
4. **memtrace big-allocation tracer**: the counting allocator now logs
   every allocation ≥ 4 MiB with its call site to /tmp/zjxl-mem.log when
   `--timing` is on (the live-set totals alone cannot say *which* stage
   made a block).

## Measurements

7-image corpus, effort 7 default, ReleaseFast, 2-core box, images by
sha256 prefix. Output byte-identical per image (cmp) and over the mode
sweep (efforts 5/9, `-p`) on two images; `zig build test` 205/205.

- **Requested column capacity** on `#6(95755fe1)` (2048×2048 RGBA):
  146 → 132 MiB; `distinct=5,772,774` rows over `total=8,396,288`
  sampled pixels.
- **Peak RSS**: flat within ±0.5 MiB on every corpus image (the box's
  backing allocator recycles the freed intermediate blocks, so the
  requested-byte cut does not surface in ru_maxrss). The round is
  capacity hygiene plus instrumentation, not a claimed RSS win on this
  box.

## Where the peak actually is (established this round)

`#6(95755fe1)` at the gather end: **planes 67 MiB + training columns
132 MiB + dedup table 64 MiB + ~14 MiB of misc** = 276 MiB current RSS —
the whole-process peak (the split frees the table: 210 MiB; tokenize
peaks ~150 MiB after the columns die). Three structural facts follow:

- The peak is *inherent to the current architecture*: the plane copies
  (tokenize input), the 23 B/row training columns and the 1.5x-sized
  dedup table must coexist during gather.
- The `u16`-per-sample input `PixelBuffer` (a 56 MiB block for a 29.6M
  sample 8-bit image — every 8-bit sample costs two bytes there) is *not*
  at the peak: it is freed before the patch search; it only lifts the
  channels-stage footprint (97 MiB on `#6`). Logged as hygiene, not
  fixed this round.
- Sub-phase profile of the split (sequential, `#6`): fill 28.2 s, rows
  3.2 s, sweep 2.2 s, hist 1.5 s, max-scan 0.52 s, split-partition 1.3 s
  — the rows phase is the largest remaining non-fill scatter cost.

## Research notes (measured and rejected this round)

- **Page-allocating TreeSamples** (columns + table through
  `std.heap.page_allocator`): gather-end RSS 275 vs 276 MiB — the smp
  allocator already returns/recycles these blocks; no win.
- **All-constant-node skip** (skip the rows phase when every property is
  single-valued in the node): the corpus has almost none — 0 nodes on the
  photos, 14 of 5,495 on `#3(d985d99c)` (~0.1% of samples).
- **Sweep sparsity bounding** (track above/below/row nonzero extents to
  shorten `estimateBits`/`rowExtraBits`/row-move loops): measured
  extent sum 1.137G vs the 1.332G bound on `#6` — only ~15% of the sweep
  volume; not worth the tracking cost. On `#3(d985d99c)` it is 31%.
- **Rows-into-fill fusion** (derive the per-predictor histogram rows from
  the first property's fills instead of a separate 14-pass scatter):
  viable in principle (integer-identical, the sweeps can run after a
  barrier), but the fill-then-sweep interleaving is load-bearing — the
  per-(property, predictor) fill needs a zeroed table, which today's
  sweep-then-zero discipline provides for free, so the donor property's
  fills would need per-fill memsets (69 KB × 14 per node for a wide
  property) or a two-barrier fill/sweep split across the lanes. Both
  forms cost complexity out of proportion to the ~4% wall-time win;
  documented here for the next round.
