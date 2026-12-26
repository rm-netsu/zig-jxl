# N+10. Lossless path: libjxl-parity tree-training sampling (1.65x encode, −40% CPU, lower RAM)

*§N+10 of the original CHANGES.md. Landed 2026-12-13 in commit `023fee8`
("Lossless path: libjxl-parity tree-training sampling (1.65x encode, -40%
CPU)").*

**Goal**: the `--timing` instrumentation of §N+9 showed ~92% of the
default-effort encode inside MA-tree training (gather + FindBestSplit),
and the single biggest algorithmic gap to libjxl: the port trained its
tree on **every** pixel while libjxl samples a per-effort fraction
(`ModularOptions::nb_repeats`). This round ports libjxl's sampling
exactly, plus one port-side improvement: skipped pixels skip the whole
prediction pass.

**Implemented** (`jxl-modular/stream.zig`, `src/codec/encoder.zig`):
- **`GatherTreeData` sampling**: per-channel fraction
  `min(1, nb_repeats)` with libjxl's floor `max(f, min(1, 1024/(w·h)))`
  (small channels — palette meta channels — still contribute fully);
  the gate is the fixed-seed xorshift128+ `use_sample` with
  `threshold = (2^32−1)·f` over the sum's high 32 bits, one draw per
  pixel in raster order, bit-for-bit the libjxl sequence.
- **Skip-on-miss fast path** (beyond libjxl): a non-sampled pixel
  skips property computation and all 14 predictor evaluations — only
  the WP error update runs. `weighted.State.predict` writes a scratch
  output only; the error state advances in `updateErrors` alone, so
  sampled pixels see identical WP predictions and the gathered sample
  set is exactly the one libjxl's (always-predict-then-maybe-add)
  structure would produce.
- **`LearnTree` threshold scaling**: `required_cost =
  pixel_fraction·0.9 + 0.1` from the actually-achieved
  NumSamples/total_pixels ratio (was the hardcoded 1.0 of full
  sampling), so a partially-sampled tree stops growing at the same
  relative cost — the exact libjxl semantics.
- **Tier ladder** (`TierParams.nb_repeats`, libjxl enc_modular.cc):
  e10/e9 0.65, e8 0.55, e7 0.5, e6 0.35, e5 0.25, e4 0.15; fixed-tree
  tiers (e1-e3) train nothing. The property-quantization sampling
  (`CollectPixelSamples`, fraction × 0.1) follows the same field, so
  at the default effort it stays 0.05 exactly as before.
- **Capacity scaling**: `prepareForSamples` reserves
  `fraction·w·h + 64` per channel (libjxl's reservation), halving the
  tree-sample table growth at the default effort.
- **`--nb-repeats F` CLI / `EncodeOptions.nb_repeats_override`**:
  scales *only* the gather fraction (the property-quantization fraction
  keeps the tier value). `--nb-repeats 1` restores full-pixel training
  and is **bit-identical to the previous release** (cmp-verified) — the
  documented escape hatch for maximum ratio and a regression anchor.

**Validation**: `zig build test` 204/204; all 7 corpus images at the
default effort decode pixel-exactly (PIL compare); `--nb-repeats 1`
cmp-identical to the §N+9 binary on d985d99c... and c66d1981... at
effort 7 and on the effort-9 spot set; effort sweep 1-9 roundtrips
unchanged (sampling is an encoder-side search heuristic — the tree
token stream codes whatever tree the search picked, so any sampled
tree is a valid bitstream).

**Results** (default effort 7, same machine and method as §N+9):

| image | type | encode before | after | speedup | peak RSS before | after | size before | after |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 11a5987e... | photo RGBA | 60.2 s | 36.6 s | 1.64x | 526 MB | 521 MB | 2,358,742 | 2,398,103 |
| 95755fe1... | photo RGBA | 87.3 s | 52.1 s | 1.68x | 617 MB | 528 MB | 5,115,651 | 5,124,281 |
| d985d99c... | art | 27.6 s | 17.3 s | 1.60x | 275 MB | 271 MB | 1,070,423 | 1,091,864 |
| c66d1981... | web art | 1.69 s | 1.14 s | 1.48x | 47 MB | 49 MB | 69,097 | 71,442 |
| c73843ee... | art | 3.88 s | 2.72 s | 1.42x | 87 MB | 88 MB | 173,885 | 173,685 |
| 573278cb... | art | 71.0 s | 41.9 s | 1.69x | 584 MB | 528 MB | 2,335,110 | 2,371,310 |
| 845a3c43... | art | 53.1 s | 32.4 s | 1.64x | 537 MB | 541 MB | 2,147,265 | 2,148,712 |
| **total** | 7 images | **304.8 s** | **184.2 s** | **1.65x** | | | **13,270,173** | **13,432,397** |

Decode is untouched (11.05 s vs 11.06 s corpus total). CPU time equals
wall time throughout (single-threaded), so the corpus CPU cost drops
the same 40%. Stage view (d985d99c, effort 7): gather 2.78 s → 1.55 s,
FindBestSplit 22.4 s → 12.8 s. Ratio cost of sampling: +1.2% corpus
total at e7 (+0.07%…+3.4% per image), still −1.8% vs cjxl's default;
`--nb-repeats 1` is the zero-cost point. Effort 9 corpus: 12,833,126 B
(+0.39% vs full training, −3.6% vs cjxl `-d 0 -e 9`, every image
smaller; spot timing 1.38-1.41x faster, peak RSS −33…−34% on the two
smallest images). Reference libjxl v0.12.0 djxl decodes every sampled
output pixel-exactly (e7 corpus, e9 corpus, `--nb-repeats 1` and
`0.1`, `-R 1`, `-p`), and the freshly built cjxl reproduces the
documented reference sizes exactly.

