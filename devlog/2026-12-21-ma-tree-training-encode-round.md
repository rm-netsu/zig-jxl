# MA-tree training/encode round: CPU + RAM cuts, bit-identical

*Round date: 2026-12-21. Split into an atomic commit (this one, covering the
modular MA-tree pipeline and the per-group stream building) plus a sibling
commit for the patch-search transients (`modules/patches`), which is an
independent change. Per-commit attribution numbers below were re-measured at
the split, on this commit's tree alone.*

## Goal

Cut the lossless PNG→JXL encode's CPU and peak RSS **without changing one
output byte** — every produced codestream must stay byte-identical to the
pre-round binary.

Scope of this commit: `modules/modular/src/ma_encode.zig` (tree training +
split search) and `src/codec/encoder.zig` (per-group stream building).

## What was done

1. **Tok-only residual training storage.** The per-predictor training
   residuals were `ResidualToken {tok, nbits}` (2 B each). `nbits` is a pure
   function of `tok` for the fixed hybrid-uint config used by every
   encoder-side residual stream (split_exponent 4, msb_in_token 1,
   lsb_in_token 2): tokens < 16 carry no extra bits, otherwise
   `nbits = 1 + ((tok - 16) >> 3)` (the decoder-side `readValue` reconstructs
   the same relation). Training now stores the single token byte per
   predictor and derives `nbits` via the 256-entry `kNbitsOfToken` table
   (L1-resident); the gather path debug-asserts the derivation against
   `encode().nbits`. The dedup-hash fold order is unchanged (token, then the
   same nbits value — now derived), so the hash is bit-identical. Static
   property columns shrink u32→u16 (values bounded by
   `max_property_values + 1 <= 257`). Training storage: **44 -> 26 B per
   distinct training sample**.
2. **Single-scatter fill.** `collectExtraBitsIncrease{Static,NonStatic}`
   originally did TWO read-modify-writes per sample: the per-(property,
   symbol) count row and the per-property-value extra-bit total (with a
   per-sample multiply + table lookup). The row total is a pure function of
   the count row — `Σ_sym nbits(sym) · row[sym]` — so the second RMW was
   removed from the hot loop and the value is recomputed where the sweep
   consumes it (`rowExtraBits`, over the row's nonzero extent only, a
   ~0.2% fraction of the fill volume). Same integer summands, regrouped:
   bit-identical totals. The hot loop is left with a single RMW and no
   per-sample multiply.
3. **Root-strided persistent counts scratch.** The per-node histogram
   scratch was an ArrayList resized + memset for every node
   (`max_symbols * num_predictors`). It is now one buffer sized once at the
   root's bounds and reused by every node, with per-predictor rows strided
   by `root_max_symbols` (a node's own tokens all lie below its own
   `max_symbols <= root_max_symbols`, so the row tail stays zero and every
   `[0..max_symbols]` slice is exactly the node's histogram). The per-node
   sequential preamble is down to the max-scan (kept a separate pass so
   LLVM vectorizes it) plus the node predictor's own row — the only one the
   base-bits gate needs; **leaf nodes skip the other 13 rows entirely**.
   The per-node resize/memset churn and the separate histogram pass are
   gone.
4. **Parallel row + fill + sweep lanes.** The per-predictor histogram rows
   phase now also runs on the split lanes: a lane computes its share of the
   rows (`pred_lo + k · pred_stride`, skipping the node predictor's row
   from the preamble), rendezvous at a spin barrier (every lane's sweep
   reads every row), then runs its property fill+sweep passes. The barrier
   target starts optimistic at `n_lanes` and is lowered if a thread failed
   to spawn — the dispatcher completes any failed lane's rows on its own
   thread before its own sweeps, so all rows exist before any sweep. Both
   dimensions are assigned round-robin (lane k takes properties `k,
   k+n_lanes, …` and rows `k, k+n_lanes, …`) so the cheap static-property
   passes spread across lanes instead of piling onto one. The lane
   threshold dropped 8192 -> 512 samples.
5. **Per-group stream building on lanes** (`buildStreams`,
   `src/codec/encoder.zig`). The per-group work (a rect copy out of the
   read-only full image plus the group's own local-transform search) is
   independent of every other group, so multi-group frames run it on
   `min(4, cpus)` workers over an atomic job index and append the results
   in the original order. The produced `StreamData` set is identical to the
   sequential form, so the codestream is unchanged and only wall time
   differs. `--timing` keeps the sequential form so the per-stage profile
   stays additive.

## Measurements

7-image corpus (8-bit photo/art RGB/RGBA, 0.14–8.7 MB), effort 7 default,
ReleaseFast, 2 cores. Images are cited by ordinal + sha256 prefix of the
source file, never by filename. Two runs per state; per-image min for
wall/CPU (robust against sandbox noise), max for peak RSS (the peak is a
deterministic allocation). Comparison is **this commit's binary vs the
parent commit's binary**, both rebuilt with identical flags.

- **Output: byte-identical on all 7 images** (sha256 of the .jxl equal),
  and on a variant sweep over two corpus images (`#2(c73843ee)`, the
  small web graphic, and `#5(845a3c43)`, the patch-heavy art image):
  efforts 1/5/9, `--patches 0|1`, `--responsive 1`, `-p`,
  `--nb-repeats 1`, `--colorspace 1`, `--palette-colors 0`,
  `--group-size-shift 0/3`.
- **Peak RSS** (MiB, effort 7): `#6(95755fe1)` 378.4 -> 278.4 (**−26.4%**),
  `#4(11a5987e)` 272.9 -> 212.9 (−22.0%), `#5(845a3c43)` 253.1 -> 217.3
  (−14.1%), `#3(d985d99c)` 142.0 -> 130.7 (−8.0%); the others move little
  (they peak in other phases).
- **Wall**: corpus total 148.2 -> 141.6 s (−4.5%); CPU 187.6 -> 185.3 s
  (−1.2%).
- `zig build test`: 205/205.

## Research notes

- The fill floor (~11.5 cycles/sample with both scatters, measured on
  `#3(d985d99c)` at e7, 3.2 GHz) was previously probed with five measured
  alternatives — software prefetch, register accumulation, and three
  scheduling variants — all of which LOST against the plain loop (details
  recorded in the `collectExtraBitsIncreaseStatic` comment so they are not
  retried). The single-scatter form removes the second RMW from that loop
  rather than trying to outschedule it.
- The fill destination is L1-resident for every corpus fill call (used
  rows × max_symbols ≤ 16 KB), which is why removing the second scatter
  (not the first) was the only profitable fill change.

## Known remaining opportunities (not taken in this round)

- The write-phase peak is now the token block itself (8 B/sample; the
  value field needs the full residual range, so 4 B packing is impossible
  without an entropy-layer interface change). An interleave of
  tokenize→count→re-tokenize-per-section would cut it at ~2–4% extra CPU.
- The gather phase is single-threaded (its dedup table is shared mutable
  state).
- Building with `-Dcpu=x86_64_v3` measured ±0–3%.
