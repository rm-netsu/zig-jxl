# Split-search rows derived from donor fill tables (bit-identical)

*Round date: 2026-12-27.*

## Goal

Cut lossless-encode CPU without touching one output byte, continuing the
FindBestSplit line of rounds. A sampling CPU profile of the reference
photo `#6(95755fe1)` (new `--profile` aid, 1 kHz ITIMER_PROF, ~44k
samples) had attributed the sequential budget as: fill 75.3% (both
static/non-static scatter forms), **rows 9.3%**, propFillSweep 3.6%,
gather ~6% (addSample 2.3% + dedup-table maintenance 2.4%), entropy
~4%. The rows phase — fourteen per-predictor histogram-row scatter
passes over the node's sample range, one pass per predictor, run by
every lane before a barrier and consumed by every lane's sweeps — was
the largest remaining item after the fill, whose inner loop is at its
measured floor (the 4x-unrolled disassembly was re-checked this round:
3 loads + imul + RMW per sample, port- and dependency-bound).

## What was done

The rows are no longer scattered. **A lane's first property that
actually runs its fills becomes the row *donor***: summing the donor's
fill table over its used-value rows yields exactly the per-predictor
histogram row that the scatter pass would have produced —

```
row[t] = Σ_p count_increase[p][t]
       = Σ_i (cnt_i · [rtok_pred_i == t])   (regrouped by property value)
```

— a regrouping of the same integer summands, so the derived row and
`rowExtraBits` over it are bit-identical to the scattered form. The
sum costs `used_rows × max_symbols` adds (the static channel/group
donors usually sum a handful of rows) instead of a scatter pass over
`end - begin` samples; when the donor's table is too wide for the
node's range (`used_rows × max_symbols ≥ 5 × range`) the lane falls
back to the original scatter, now writing into its own private buffer.

Because every lane now produces its own rows, the **barrier between
the rows phase and the sweep phase is gone entirely** — lanes share no
mutable state at all, and the per-node sequential preamble stays the
max-scan plus the gate's single row.

Two discipline details make the derivation exact:

- The fill/sweep interleave leaves the `last_used` row unconsumed
  inside a property pass (the sweep runs `i < last_used`; the leftover
  is zeroed once after the predictor loop), so the next predictor's
  fill would add onto it. The derivation captures `last_used` and
  zeroes it immediately, restoring the all-zero re-entry invariant
  between predictors.
- The derivation writes the row's `[0, max_symbols)` extent only — the
  same extent every reader (the sweep's `counts_above` memcpy,
  `rowExtraBits`, later properties' sweeps) touches — so the reused
  lane buffers need no per-node zeroing on the derive path. The
  scatter fallback zeroes `[0, num_predictors × stride)` before use,
  exactly as the old shared buffer did.

`--timing` keeps the sequential form (rows loop + shared buffers), so
the per-phase profile stays single-threaded and additive; the win shows
up in the default parallel mode.

## Measurements

7-image corpus, effort 7 default, ReleaseFast, 2-core box (~1.5
effective cores), images by sha256 prefix; A/B = interleaved medians of
alternating old/new runs (2 rounds), CPU = user+sys (wait4):

| image | wall | cpu |
|---|---:|---:|
| #4(11a5987e) | −4.4% | −5.2% |
| #6(95755fe1) | −7.4% | −7.8% |
| #3(d985d99c) | −5.0% | −5.7% |
| #1(c66d1981) | −9.6% | −4.2% |
| #2(c73843ee) | −5.4% | −5.3% |
| #7(573278cb) | −5.9% | −6.8% |
| #5(845a3c43) | −5.0% | −5.8% |
| **total** | **−5.8%** | **−6.4%** |

Post-round profile on `#6(95755fe1)`: `laneRows` (previously 9.3% of
samples) is gone; the fill now accounts for 82.6% of the remaining
samples — consistent with the rows phase being replaced by sums that
cost a few per-node table walks.

## Validation

`zig build test` 205/205; output byte-identical on all 7 corpus images
(cmp) and over 10 option modes × 4 images (efforts 1/3/5/9/10,
progressive, responsive, `--nb-repeats 1`, `--group-order 1`,
`--patches 0`); the sequential `--timing` form verified byte-identical
before the lane path was measured.

## Research notes (measured and rejected this round)

- **Per-node duplicate-property fill skip**: two property columns that
  are byte-equal over a node's range make the later column's
  fill+sweep provably dead (equal columns ⇒ identical candidates, and
  the fold's cross-property comparisons are strict `<` in property
  order). Implemented and measured: the equal columns turned out to be
  exactly the already-constant ones (the constant-property fast exit
  skipped them anyway — fill volume was unchanged; only their `hist`
  passes were saved), and the pairwise-detection cost on photographs
  (where duplicates are ~2%) cancelled the art-image savings: corpus
  CPU +0.8%. Reverted; the proof sketch is kept here for a future
  corpus where quantized columns coincide non-trivially.
- **Small-node lane threshold**: nodes below `kSplitLaneMinRange` (512)
  run sequentially and account for only 0.6-1.4% of the fill volume
  (`seq_nodes`/`seq_fill_volume` instrumentation, since removed) —
  no lever there.
- **Rows-into-fill fusion with a shared table** (the form noted by the
  previous round): confirmed blocked by the sweep-then-zero discipline
  — a donor property's fills must either re-zero per predictor
  (memsets of the full table) or split fill/sweep across two barriers.
  The per-lane derivation sidesteps both: each lane owns its rows, so
  no barrier exists at all.
- **Entropy-stage parallelization** (histograms/choose-uint/ANS builds
  ~3.3% wall on `#6`): viable per-cluster/per-context, but the BitWriter
  serialization is sequential and the split of compute/store phases
  touches every `EntropyEncodingData` caller; deferred as the next
  candidate (~1.5-2% corpus).
