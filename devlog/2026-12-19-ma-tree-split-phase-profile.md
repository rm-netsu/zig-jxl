# N+11. MA-tree training: split-phase profile, fill floor established, layout hardening

*§N+11 of the original CHANGES.md. Landed 2026-12-19 in commit `d76bbd7`
("MA-tree training: split-phase profile, fill floor established, layout
hardening").*

**Goal**: the sampling round (§N+10) left `FindBestSplit` at ~70% of the
default-effort encode, with a standing TODO to "restructure the fill
cache-friendly". This round split the phase, measured it, and closed
that TODO with data instead of a guess.

**Implemented** (`jxl-modular/ma_encode.zig`):
- **Phase timers**: `--timing` now prints separate wall time for the
  fill (`CollectExtraBitsIncrease`), the sweep (incremental update +
  `estimateBits`), and the per-property histogram pass, alongside the
  existing volume counters — plus a footprint-bucket trace (calls /
  iterations / ns-per-iter by touched `count_increase` size class).
- **Fill-call dump**: one `--timing`-gated dump per process of a large
  fill call's exact input columns (property column, all 14 predictor
  token columns, multiplicity column) to `/tmp/fill_dump.bin`; the
  offline harness `scripts/fill_bench.zig` replays it (correctness
  cmp + rdtsc timing) so future experiments run in seconds against
  production data instead of 40-second encoder runs.
- **The fill floor, measured**: the scatter destination is L1-resident
  for every corpus fill call (≤ 16 KB touched), the loop runs at
  ~11.5 cycles/sample, and five restructures all lose — prefetch ±0%,
  (p, tok) run accumulation +55% (runs average 1.36 samples — the
  dedup'd stream keeps the token changing), ebi-only registerization
  +5%, parity double-buffering +4%, predictor fusion ×1.5-2.4. All
  numbers are recorded in the `CollectExtraBitsIncrease` profile note
  so they are not retried; the "cache-friendly fill" TODO is closed
  as not actionable on this class of machine.
- **Layout hardening**: the two fill functions are `noinline` now —
  while adding the timers, the inlined copy lost 33% to code placement
  alone (identical instructions, different layout). Pinned out-of-line
  with the sensitivity documented.

**Result**: bitstream byte-identical to §N+10 (cmp per corpus image,
efforts 7 and 9; e9 corpus total 12,833,126 B unchanged), corpus
effort-7 encode 183.4 s vs 184.2 s (parity within noise), peak RSS
within ±2 MB. The golden corpus under `scripts/golden/` was regenerated
with the current binary — the previous files predated the sampling
round (they were full-training outputs, ~1% smaller) and are
superseded.

**Validation**: `zig build test` 204/204; all 7 corpus images
pixel-exact after roundtrip at effort 7 (PIL) and effort 9 (PIL);
effort-9 corpus size total matches §N+10 exactly; reference djxl
compatibility unchanged (the bitstream is byte-identical to the
§N+10 release, which was djxl-verified round and per-image).

