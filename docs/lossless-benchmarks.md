# Lossless compression benchmarks vs reference cjxl

How the encoder's lossless (modular) path compares with the reference
libjxl encoder on the project's sample corpus, and why the numbers look
the way they do. Numbers below are codestream file sizes in bytes.

## Setup

- **Reference**: libjxl **v0.12.0** `cjxl`/`djxl`, built from the tagged
  release with `JPEGXL_ENABLE_TOOLS=ON` (validation/build_libjxl.sh).
- **Corpus**: 7 PNG images — two photographs with alpha
  (2470x1737, 2048x2048), four digital-art / illustration images
  (3288x3000, 2499x2564, 1666x2347, 866x886) and one web-art image
  (558x668); 8-bit RGB/RGBA, 23,451,407 bytes total, three of them
  carrying ICC profiles. Images are identified by the sha256 prefix of
  each source PNG, never by filename.
- **Lossless comparison**: `cjxl -d 0` (cjxl's **default is lossy**
  `-d 1.0` — that is a different race, noted at the bottom). Group size
  left at each codec's default (256); no other non-default options.
- **Losslessness check**: every zig-jxl output was decoded back to PNG
  and compared byte-for-byte with the source pixels (PIL); every
  cross-decoder combination was checked both ways (djxl decodes zig-jxl
  files and zig-jxl decodes cjxl files pixel-exactly).

## Results

Corpus totals:

| encoder | settings | bytes | vs `cjxl -d 0 -e 7` |
|---|---|---:|---:|
| cjxl | `-d 0 -e 7` (default effort) | 13,683,992 | — |
| **zig-jxl** | **`-e 7` (default, pre-2026-12-27)** | **13,379,397** | **−2.2%** |
| **zig-jxl** | **`-e 7` (current default)** | **13,329,416** | **−2.6%** |
| zig-jxl | `-e 7 --nb-repeats 1` (full-pixel training) | 13,270,173 | −3.0% |
| cjxl | `-d 0 -e 9` | 13,311,401 | −2.7% |
| **zig-jxl** | **`-e 9` (default)** | **12,833,126** | **−6.2%** (−3.6% vs cjxl e9) |
| zig-jxl | `-e 9 --nb-repeats 1` (b05ea7c measurement) | 12,783,486 | −6.6% (−4.0% vs cjxl e9) |
| cjxl | `-d 0 -e 10` (max effort) | 12,692,076 | −7.2% |
| zig-jxl | `-e 10 --nb-repeats 1` (b05ea7c measurement) | 12,763,962 | −6.7% (+0.6% vs cjxl e10) |
| cjxl | `-d 0 -e 7 -R 1` (squeeze) | 17,615,495 | +28.7% |

The pre-2026-12-27 default row is the per-image column below re-summed
(the old 13,432,397 total predated the final predictor-policy details
and was internally inconsistent with its own per-image column); the
2026-12-27 effort-7 tier round took another 0.37% off (see its section
at the bottom).

Read: zig-jxl's **default** beats cjxl's default on 6 of 7 images
(−3.1%…−11.9%, the exception being the noisiest photo at +0.5%) and by
−2.2% corpus total (−2.6% after the effort-7 tier round), while training
its tree on a 50% pixel sample —
exactly the sampling discipline cjxl itself uses at effort 7; asking
for the full-pixel training back (`--nb-repeats 1`) restores the
previous −3.0% total (cjxl beaten on every image). At efforts 9-10 both
encoders sample 65%, and zig-jxl's default `-e 9` still beats cjxl's
`-e 9` by 3.6% corpus total (−0.9%…−14.9% per image) at 0.39% above
its own full-training sizes. Beyond the ladder, `-e 11` (the
2026-12-27 kTectonicPlate port) picks per-image attempt winners and
measures −8..−10% vs `-e 10` on the two images run at that tier so far.

Per image (PNG size, then lossless JXL size; the zig-jxl e9/e10 columns
are the b05ea7c full-pixel-training measurements, kept for reference —
the current e9/e10 defaults sample 65% like cjxl, see the sampling-round
section below; e7 is the current default):

| image | type | PNG | cjxl e7 | zig-jxl e7 | cjxl e9 | cjxl e10 | zig-jxl e9¹ | zig-jxl e10¹ |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 11a5987e… | photo RGBA | 5,410,279 | 2,386,238 | 2,398,103 | 2,292,118 | 2,263,972 | 2,211,785 | 2,257,458 |
| 95755fe1… | photo RGBA | 8,735,096 | 5,287,286 | 5,124,281 | 5,259,074 | 5,018,048 | 5,014,882 | 5,017,346 |
| d985d99c… | art RGB | 1,813,405 | 1,108,011 | 1,091,864 | 1,063,590 | 1,012,488 | 1,011,606 | 1,010,208 |
| c66d1981… | web art RGBA | 140,387 | 81,083 | 71,442 | 75,700 | 63,059 | 63,192 | 62,653 |
| c73843ee… | art RGBA | 349,759 | 183,968 | 173,685 | 180,181 | 168,197 | 165,989 | 167,623 |
| 573278cb… | art RGB | 3,671,974 | 2,413,032 | 2,371,310 | 2,297,640 | 2,192,388 | 2,195,330 | 2,192,453 |
| 845a3c43… | art RGB | 3,330,507 | 2,224,374 | 2,148,712 | 2,143,098 | 2,065,334 | 2,029,292 | 2,056,221 |

¹ measured with full-pixel tree training (`--nb-repeats 1` behavior);
spot re-measurement on the current binary: c66d1981… 63,059,
c73843ee… 168,197, d985d99c… 1,012,720 — within −0.2%…+1.3%
of the tabled values (the b05ea7c run predates the final predictor-set
policy details).

The multi-megapixel images took 13-16 minutes per encode at efforts 9-10
with full-pixel training (see the timing table); the 65% sampling of the
current e9/e10 defaults cuts roughly 30% off that (spot-measured
1.38-1.41x on the two smallest images). The per-image pattern: at equal
max effort with full training the two implementations are at parity
(zig-jxl −0.9% on the web-art image to +2.1% on the noisiest photo,
+0.5% geometric mean); zig-jxl `-e 9 --nb-repeats 1` alone matched
cjxl's max effort on average and beat cjxl's own `-e 9` by 1.2-16.7%
per image (cjxl's e9 still runs its streaming handicap on > 8-group
images).

Timings (2-core VM, single-threaded encode, ReleaseFast, full-pixel
training — the pre-sampling encoder; efforts 9-10 reached ~16 minutes
on the multi-megapixel images):

| image | cjxl e7 | zig-jxl e7 (full training) | cjxl e10 | zig-jxl e10 (full training) |
|---|---:|---:|---:|---:|
| 11a5987e… | 6.3 s | 123.1 s | 256.0 s | 793.0 s |
| 95755fe1… | 9.7 s | 292.0 s | 215.7 s | 649.3 s |
| d985d99c… | 3.5 s | 66.6 s | 128.8 s | 454.3 s |
| c66d1981… | 0.4 s | 3.9 s | 14.1 s | 47.5 s |
| c73843ee… | 1.0 s | 8.8 s | 29.0 s | 85.5 s |
| 573278cb… | 7.4 s | 175.6 s | 295.1 s | 840.1 s |
| 845a3c43… | 6.3 s | 129.6 s | 317.1 s | 808.6 s |

## Why zig-jxl beats cjxl at effort 7

cjxl 0.12 routes **lossless efforts 7-9 through the streaming encoder**
(`CanDoStreamingEncoding`: any frame with more than 8 groups) whenever the
image has more than 8 groups: the streaming path encodes per-group local
MA trees (no shared global tree) to keep memory flat, which costs ratio.
Only effort 10 (kGlacier) always takes the classic path with one learned
global tree. zig-jxl always takes the classic path, so even with
cjxl's own 50% training sample:

- 6 of the 7 sample images have > 8 groups → cjxl e7/e9 run handicapped;
  zig-jxl's default beats cjxl's default on 6 of 7 images (−1.5% on
  mixed art, −3.1% on the smoothest photo, −5.6% and −11.9% on the
  small RGBA art images; +0.5% on the noisiest photo, where the sampled
  14-predictor search loses slightly more tree accuracy than cjxl's
  2-predictor one), −1.8% by corpus total and −3.9% per-image geometric
  mean. With `--nb-repeats 1` (full training) it wins every image
  (−1.1%…−14.8%, −5.1% geometric mean, −3.0% total).
- At equal **max** effort with full training the two implementations are
  at parity (same algorithm family, bit-compatible streams): zig-jxl
  `-e 10 --nb-repeats 1` vs `cjxl -d 0 -e 10` land within −0.9%…+2.1%
  per image (+0.5% mean, +0.6% by corpus total).

## Where zig-jxl deviates from libjxl on purpose

1. **Variable predictor set at every effort and frame type** — libjxl's
   `kUndefinedPredictor` ladder trains the MA tree over
   `Predictor::Best` = {Gradient, Weighted} at efforts 4-9, Variable
   only at glacier, Zero for squeeze residuals. zig-jxl always trains
   with the full 14-predictor Variable set: the Best-set output measures
   2.0% (mixed art) to 7.1% (web art) larger than the Variable-set output
   at effort 7, and the Zero-set squeeze output 0.2-0.6% larger than
   Variable — at the cost of a somewhat larger tree and slower training.
   This is why zig-jxl's tree search remains ~7x the per-split work of
   cjxl's even at equal sampling fractions.
2. **Tree-training sampling was full until the sampling round** — the
   port used to train on every pixel (better ratio, much slower); it now
   follows libjxl's `nb_repeats` ladder exactly (see the sampling-round
   section), with `--nb-repeats 1` as the documented escape hatch back
   to full training.

## Notes for reading the table

- **cjxl's default is lossy.** `cjxl in.png out.jxl` without `-d 0`
  produces a distance-1.0 VarDCT file (~3.8 MB total on this corpus, and
  visibly lossy: max channel diff 255 on the web-art image). Any
  "default vs default" comparison of *lossless* codecs must use
  `cjxl -d 0` — the numbers above all do.
- **Squeeze (`-R 1`) loses on this corpus for both codecs** (+28.7%
  total for cjxl e7-R1; zig-jxl's squeeze agrees within ~2%). The corpus
  is noisy photographs (no inter-scale redundancy) and flat digital art
  (palette-friendly, and Squeeze disables the palette passes). Squeeze
  remains useful for smooth photographic content and is required for
  progressive lossless; it is just not a ratio win here.
- **Patches find nothing on this corpus** — `--patches 0` and `1`
  produce identical files for both encoders (verified), so the patch
  machinery is ratio-neutral here.
- cjxl `-e 8` and zig-jxl `-e 8` sit between the e7 and e9 rows
  (measured zig-jxl e8: c66d1981… 64,768 and c73843ee… 169,819 —
  2-6% below e7 at 4x e7's time) and are omitted from the table for
  space.

## Encode performance: the bit-exact optimization round

The whole lossless encoder path was optimized for wall/CPU time and peak
RAM with a strict **bit-exactness** requirement: every change produces
the identical output file, verified by `cmp` against the pre-optimization
binary on the full corpus (encode and decode, all 7 images) and at
efforts 9/10; `-R 1`, `-p`, `--group-size-shift 2` and efforts 1-9
re-verified lossless by pixel comparison. Compression results in the
tables above are unchanged.

Timings on this machine (2-core VM, single-threaded ReleaseFast; the
historical timing table above was taken on a different, slightly slower
host — compare rows within a table, not across tables):

| image | type | encode before | after | speedup | peak RSS before | after |
|---|---|---:|---:|---:|---:|---:|
| 11a5987e… | photo RGBA | 112.2 s | 61.2 s | 1.83x | 589 MB | 520 MB |
| 95755fe1… | photo RGBA | 163.9 s | 88.8 s | 1.85x | 679 MB | 628 MB |
| d985d99c… | art | 50.5 s | 27.6 s | 1.83x | 330 MB | 271 MB |
| c66d1981… | web art | 2.90 s | 1.66 s | 1.75x | 55 MB | 48 MB |
| c73843ee… | art | 6.64 s | 3.80 s | 1.75x | 98 MB | 87 MB |
| 573278cb… | art | 130.3 s | 70.6 s | 1.85x | 680 MB | 585 MB |
| 845a3c43… | art | 98.1 s | 53.6 s | 1.83x | 619 MB | 540 MB |
| **total** | | **564.6 s** | **306.7 s** | **1.84x** | | |

Decode is unchanged (~2.0-2.7 s per multi-megapixel image, equal to the
baseline within noise): the lossless pipeline is encoder-dominated, and
the encoder's ratio advantage comes from the full 14-predictor Variable
tree trained over every pixel — the optimization round makes that policy
1.8x cheaper instead of trading it away.

What changed (all in
`devlog/2026-12-13-lossless-encode-speedup-bit-identical.md`, §N+9): fused
single-pass tree-sample gathering with dedup-before-append; `FindBestSplit`
scratch buffers hoisted out of the node loop; exact 8-lane
`estimateBits`/`FastLog2f` (the f32 accumulation order is preserved, so
split decisions are bit-identical); a comptime LUT for the `EstimateCost`
context scan; an
interior no-edge-cases fast path for training/tokenization/decoding;
exact token-list capacity reservation; the input pixel buffer and the
group-covered full-image planes freed as soon as they are dead.
Two "obvious" wins were measured and rejected as regressions (a fused
all-predictor histogram fill and a single-valued-property skip) — the
code comments at the call sites explain why.

## Encode performance: the rows-derivation round

A new `--profile` sampling CPU profiler (1 kHz ITIMER_PROF, offline
addr2line symbolization — see
`devlog/2026-12-27-profile-flag.md`) gave the first whole-process
function histogram of the default encode. On `#6(95755fe1)`:
fill 75.3% of samples, **rows 9.3%**, propFillSweep 3.6%, gather ~6%,
entropy ~4% — the fill's inner loop was re-verified at its
architectural floor (4x-unrolled, port- and dependency-bound), so the
rows phase was the attack surface.

The per-predictor histogram rows that every property's sweep seeds
from are no longer scattered over the node's sample range: each lane's
first running property donates them — summing a fill table over its
used-value rows regroups the same integer summands the scatter pass
adds, so the derived rows (and their `rowExtraBits`) are bit-identical,
at `used_rows × max_symbols` adds instead of a `range`-long pass. With
every lane owning its rows, the rows-before-any-sweep barrier between
lanes disappears as well. A wide-donor scatter fallback covers nodes
where the sum would cost more than the pass. Details and the rejected
alternatives (a per-node duplicate-property skip that measured
CPU-neutral, the small-node sequential share of 0.6-1.4%, entropy
parallelization deferred):
`devlog/2026-12-27-row-derivation-no-barrier.md`.

The same round frees the tree-training sample lists (the 10%
pixel/diff sub-samples and the per-group/channel counts) right after
the quantization thresholds are built instead of at the end of
`trainTree` — they were dead through the gather phase, which is the
process peak on training-heavy images:
`devlog/2026-12-27-training-buffer-frees.md`.

A/B on the 7-image corpus (interleaved medians, CPU = user+sys; every
output byte-identical, 205/205 tests):

| image | wall | CPU | peak RSS |
|---|---:|---:|---:|
| 11a5987e… | −4.4% | −5.2% | — |
| 95755fe1… | −7.4% | −7.8% | −6.9 MiB |
| d985d99c… | −5.0% | −5.7% | — |
| c66d1981… | −9.6% | −4.2% | — |
| c73843ee… | −5.4% | −5.3% | — |
| 573278cb… | −5.9% | −6.8% | — |
| 845a3c43… | −5.0% | −5.8% | — |
| **total** | **−5.8%** | **−6.4%** | |

Post-round profile: the rows function is gone from the sample
histogram; the fill now accounts for 82.6% of the remaining CPU — the
known floor plus the ratio-carrying 14-predictor policy.

## Encode performance: the sampling round

The `--timing` instrumentation showed ~92% of the default-effort encode
inside MA-tree training, and the one big algorithmic gap left to libjxl:
the port trained its tree on every pixel, libjxl samples a per-effort
fraction (`nb_repeats`). This round ports libjxl's sampling exactly —
the fixed-seed xorshift128+ `use_sample` gate, the per-channel
`1024/(w·h)` floor, the `required_cost = fraction·0.9+0.1` threshold
scaling — plus one port-side extra: a non-sampled pixel skips property
computation and all 14 predictor evaluations (libjxl computes them and
throws them away; only the WP error update must run on every pixel, and
it does). `--nb-repeats F` (encoder option `nb_repeats_override`)
rescales the gather fraction only; `--nb-repeats 1` is bit-identical to
the pre-sampling encoder, verified by `cmp`.

Default effort 7, same machine and method as the previous table (the
"before" column is the §N+9 encoder):

| image | type | encode before | after | speedup | peak RSS before | after | size before | after |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 11a5987e… | photo RGBA | 60.2 s | 36.6 s | 1.64x | 526 MB | 521 MB | 2,358,742 | 2,398,103 |
| 95755fe1… | photo RGBA | 87.3 s | 52.1 s | 1.68x | 617 MB | 528 MB | 5,115,651 | 5,124,281 |
| d985d99c… | art | 27.6 s | 17.3 s | 1.60x | 275 MB | 271 MB | 1,070,423 | 1,091,864 |
| c66d1981… | web art | 1.69 s | 1.14 s | 1.48x | 47 MB | 49 MB | 69,097 | 71,442 |
| c73843ee… | art | 3.88 s | 2.72 s | 1.42x | 87 MB | 88 MB | 173,885 | 173,685 |
| 573278cb… | art | 71.0 s | 41.9 s | 1.69x | 584 MB | 528 MB | 2,335,110 | 2,371,310 |
| 845a3c43… | art | 53.1 s | 32.4 s | 1.64x | 537 MB | 541 MB | 2,147,265 | 2,148,712 |
| **total** | 7 images | **304.8 s** | **184.2 s** | **1.65x** | | | **13,270,173** | **13,432,397** |

- **Time/CPU**: 1.65x corpus total (CPU = wall throughout, so −40% CPU
  energy-equivalent work per encode). Stage view on d985d99c: gather
  2.78 s → 1.55 s, `FindBestSplit` 22.4 s → 12.8 s.
- **RAM**: the tree-sample tables (residuals, quantized property
  columns, dedup table) scale with the sampled count — peak RSS −14%
  and −9% on the two images whose peak is training-dominated, flat
  elsewhere (their peak is the plane copies, not training).
- **Ratio**: +1.2% corpus total (+0.07%…+3.4% per image; the noisiest
  photo and the web-art image pay the most, the smoothest photo and
  art almost nothing). The default still beats cjxl's default by 1.8%
  total; `--nb-repeats 1` restores the full-training sizes exactly.
- **Decode**: untouched (11.05 s → 11.06 s corpus total).
- **Effort 9** (0.65 sampling): 1.38-1.41x faster encode and peak RSS
  −33…−34% on the two smallest images. Full-corpus sizes:

| image | e9 default (0.65) | e9 full training¹ | cjxl e9 | default vs cjxl e9 |
|---|---:|---:|---:|---:|
| 11a5987e… | 2,272,507 | 2,211,785 | 2,292,118 | −0.9% |
| 95755fe1… | 5,021,056 | 5,014,882 | 5,259,074 | −4.5% |
| d985d99c… | 1,025,127 | 1,011,606 | 1,063,590 | −3.6% |
| c66d1981… | 64,450 | 63,192 | 75,700 | −14.9% |
| c73843ee… | 168,582 | 165,989 | 180,181 | −6.4% |
| 573278cb… | 2,220,276 | 2,195,330 | 2,297,640 | −3.4% |
| 845a3c43… | 2,061,128 | 2,029,292 | 2,143,098 | −3.8% |
| **total** | **12,833,126** | **12,783,486** | **13,311,401** | **−3.6%** (−5.4% mean) |

  Sampling at effort 9 costs +0.39% corpus total over full training
  (the noisiest photo pays +2.7%, four images pay ≤ +0.2%); the default
  `-e 9` still beats cjxl's `-e 9` on every image and sits 4.5% below
  zig-jxl's own `-e 7` default.

The remaining gap to cjxl's encode speed at effort 7 is the deliberate
14-predictor Variable search (cjxl trains 2 predictors at e7): per
split sweep, ~7x the candidate work, bought back as the ratio edge
documented above.

## MA-tree training: the split-phase profile round

The sampling round left `FindBestSplit` at ~70% of the default-effort
encode but treated it as one block. This round split it into its three
phases and measured each (`--timing` now prints per-phase wall time, the
call volume, and a footprint-bucket trace; a one-shot `/tmp/fill_dump.bin`
dev dump of a large fill call's input columns feeds the offline
micro-benchmark in `scripts/fill_bench.zig`). Effort 7 on
d985d99c… (1,666×2,347, ReleaseFast, 3.2 GHz):

| phase | time | notes |
|---|---:|---|
| gather_tree_data | 1.55 s | sampling-gated property + 14-predictor pass |
| fill (`CollectExtraBitsIncrease`) | 10.1 s | 2.76 G scatter iterations, 98 calls per node |
| node setup (max_symbols + initial counts) | ~1.6 s | 0.79 G streaming iterations |
| sweep + property histogram | 1.2 s | 4.95 M sweep steps, 0.55 G symbol steps |
| tokenize (streams) | 0.67 s | |
| **total encode** | **17.2 s** | fill = 59% of the total |

The fill runs at ~3.6 ns per sample (~11.5 cycles). The bucket trace
settles the old "cache-friendly fill" TODO: **every** fill call of the
corpus touches ≤ 16 KB — used-rows × max_symbols ≤ 4K i32 — so the
scatter destination is already L1-resident and there is no cache level
to friend. Five restructures were then built and measured against the
plain loop, and all five lost (full numbers in the
`CollectExtraBitsIncrease` profile note in `ma_encode.zig`):

- software prefetch of the RMW line: ±0% (nothing to hide);
- run accumulation in registers: +55% — (p, tok) runs average 1.36
  samples (the dedup'd stream keeps tok changing), so the flush path
  executes at 73% of samples on an unpredictable branch;
- registerizing only the `extra_bits` RMW (p runs average 10,455
  samples — the branch is free): +5% — the second RMW already hides
  behind the first;
- parity double-buffering against store-forward chains: +4% — chains
  are not the limiter;
- fusing predictors into one pass: ×2.4 (all 14) to ×1.5 (groups of
  2) — each extra token stream + scatter region costs more than the
  redundant (p, count) loads it saves.

Conclusion: the fill is at this machine's floor for the per-sample
RMW shape; the only lever that moves it is the sample count, which the
sampling round already pulled (`--nb-repeats`).

One hardening did land: the fills are `noinline` now. While adding the
phase timers, the inlined copy inside `findBestSplit` lost 33% to code
placement alone (identical instructions, different layout) — the loop
is that placement-sensitive, so it is pinned out-of-line and the
sensitivity is documented at the definition.

Corpus check after this round (same method as the sampling table):
183.4 s total at effort 7 (was 184.2 s — parity within noise), peak
RSS within ±2 MB, sizes and bitstream byte-identical to the sampling
round (cmp-verified per image). The golden corpus was regenerated: the
previous files predated the sampling round and are superseded by it.

## Parallel split lanes + peak-RAM rounds (bit-identical)

The round after §N+11
(`devlog/2026-12-20-parallel-split-lanes-peak-ram.md`) attacked the two
remaining lossless-path costs with the output bits pinned: the FindBestSplit
fill (CPU) and the patch-search / entropy-stage peaks (RAM). Images below are
the 7-image private corpus, identified by the SHA-256 prefix of each
source PNG (no filenames).

Wall time / peak RSS per image (ReleaseFast, 2-core cgroup-quota box —
the parallel win is capped by the ~1.3-effective-core quota here and
scales on real hardware):

| image | before | after | RSS before | RSS after |
|---|---:|---:|---:|---:|
| 11a5987e3405 | 36.3 s | 29.5 s | 521 MB | 377 MB |
| 573278cb8be8 | 41.3 s | 33.4 s | 527 MB | 397 MB |
| 845a3c4387b3 | 32.0 s | 26.2 s | 540 MB | 382 MB |
| 95755fe16331 | 51.3 s | 40.4 s | 527 MB | 379 MB |
| c66d1981bb39 | 1.08 s | 0.96 s | 204 MB | 204 MB |
| c73843eea746 | 2.65 s | 2.25 s | 204 MB | 204 MB |
| d985d99c84fd | 16.6 s | 13.9 s | 268 MB | 204 MB |
| **total** | **181.4 s** | **146.6 s** | | |

Output sizes are byte-identical across the whole matrix (default, e5, e9,
`--nb-repeats 1`, `-p`, `-R 1`, `--patches 0`, `--group-order 1`,
responsive, PFM fp32/fp16), cmp-verified per image and per mode; every
roundtrip stays pixel-exact.

Where the RAM went: the patch-search peak (the flood-fill background
image) dropped 12 B/px → 4 B/px by keeping the seed index instead of the
float colors; the input interleaved buffer is freed before the patch
search; the RLE preprocessing no longer materializes a full second token
block when it is about to reject it; per-stream token lists die with
their sections. The tokenize/writeFrame peaks now sit at the token block
itself, whose size is inherent to the format's token stream.

Where the CPU went: the per-property fill+sweep lanes of FindBestSplit
(one thread per lane up to min(4, cpus), joined before the sequential
fold; scratch per property, no allocation inside the lanes; `--timing`
runs sequential so the profile stays additive). The fill loop itself is
untouched — §N+11's measured floor stands.

## 8-byte tokens + exact capacity + page-allocated patch scratch (bit-identical)

Driven by a new live-set profiler (a counting allocator reporting the
requested live bytes at each `--timing` stage boundary; see
`devlog/2026-12-20-byte-tokens-patch-scratch.md`): on the 10 MP reference
image the tokenize-stage live set was 393 MiB — the token block itself,
at 12 B per element where libjxl's Token is 8 B, and with +50% ArrayList
capacity slack over the exact 18.7 M tokens. The fixes, all bit-identical
by construction and corpus-verified: the `is_lz77_length` flag packed
into bit 31 of `context` (Token 12 → 8 B, both mirror types in lockstep),
the
per-stream reservations switched to `ensureTotalCapacityPrecise` (the
count is exact; no growth realloc ever runs), and the patch-search
transients (flood-fill background, visited/is_background maps, the
seed-enqueue queue) moved to the page allocator so their pages return
to the OS at free instead of staying resident as allocator slabs — the
patch stage had been setting the process VmHWM by itself (~220 MB
touched on that image; the queue prealloc is 2x the seed-pixel count
and a smooth-sky photo plants 131 k seeds). The group-stream
tokenization also moved onto lanes (independent token lists; unchanged
per-stream order), which is a multicore win and neutral on the
quota-limited reference box.

Corpus check (7 images by SHA-256 prefix, ReleaseFast, same method as
the tables above): outputs byte-identical per image and option mode
(cmp-verified), roundtrips pixel-exact, 204/204 tests; wall time parity
within noise. Peak RSS:

| image | N+12 round | this round |
|---|---:|---:|
| 11a5987e3405 | 393 MB | 277 MB |
| 573278cb8be8 | 416 MB | 353 MB |
| 845a3c4387b3 | 399 MB | 285 MB |
| 95755fe16331 | 397 MB | 374 MB |
| c66d1981bb39 | 204 MB | 205 MB |
| c73843eea746 | 204 MB | 205 MB |
| d985d99c84fd | 204 MB | 205 MB |

(the three small images sit at the smp allocator's floor; repeated runs
of d985d99c84fd also showed 153 MB, the first-touch variance of the
allocator's slab reuse). On the reference image the tokenize live set
fell 393 → 215 MiB (71 MiB of group-stream channels + 142.7 MiB of tokens
at exact 8-byte capacity) and the patch stage's contribution to the
process peak dropped to ~21 MB (mmap'd transients).

## Round 3 rebased: stream-plane frees, palette-scan dedup, writeFrame/entropy timing, LZ77-adoption ownership fix (bit-identical)

The round-3 resource work rebased onto the current history
(`devlog/2026-12-20-lossless-resources-round3-rebased.md`): what the earlier
rounds did not already carry is the per-stream plane freeing (a stream's
channel planes drop right after its tokenization, capping the
pixel+token coexistence at one stream), the palette budgeting scan reuse
(`minmax_hint` — the second full-channel rescan is gone), the
`wf:*`/`hist:*`/`hc:*` timing granularity plus a
final `peak-rss` line, and the ownership fix of the LZ77-adoption path
in `writeFrame` (live views; the copied list headers previously dangled
on adoption).

Corpus check (7 images by SHA-256 prefix, ReleaseFast, same method as
the tables above): outputs byte-identical per image (cmp-verified, also
5/5 on the synthetic corpus and the periodic adoption-path images at
e7/e9), roundtrips pixel-exact, 205/205 tests; wall time parity
(149.0 → 146.7 s). Peak RSS:

| image | previous round | this round |
|---|---:|---:|
| 11a5987e3405 | 280 MB | 275 MB |
| 573278cb8be8 | 353 MB | 354 MB |
| 845a3c4387b3 | 285 MB | 253 MB |
| 95755fe16331 | 375 MB | 376 MB |
| c66d1981bb39 | 204 MB | 204 MB |
| c73843eea746 | 204 MB | 204 MB |
| d985d99c84fd | 204 MB | 204 MB |

The plane frees pay where the pixel+token coexistence is the peak
(845a3c4387b3, −11%); the other large images' peaks sit in the tree
training (measured floor, §N+11) and the token block itself, so they
read as parity within run-to-run noise. The CPU-side palette scan
dedup does not move wall time measurably at this corpus mix (the
single-channel palette pass is a small share of the encode), but it
removes one full-channel read per candidate channel.

## Constant-property fill skip (bit-identical)

`devlog/2026-12-27-findbestsplit-constant-prop-skip.md`: the split search
skips a property's 14 fill passes entirely when every sample of the node
carries the same property value (the sweep has zero steps there, so the
fills only write rows that are re-zeroed). The static channel/group
properties become constant in every descendant of a split on them, so
the skip removes a fifth of the whole fill volume. With the follow-up
reservation/instrumentation round
(`devlog/2026-12-27-precise-training-reservations-instrumentation.md`):

- **Output byte-identical** on the corpus (cmp per image, all efforts
  and modes re-verified), **205/205 tests**.
- Fill volume −20.4% corpus-wide (−16%…−24% per image), fill phase
  114.8 → 92.0 s sequential.
- Encode wall (default mode, A/B of two ReleaseFast binaries):

| image | before | after |
|---|---:|---:|
| 11a5987e3405 | 29.0 s | 26.5 s |
| 95755fe16331 | 40.2 s | 35.1 s |
| d985d99c84fd | 13.3 s | 12.3 s |
| c66d1981bb39 | 0.9 s | 0.8 s |
| c73843eea746 | 2.2 s | 2.2 s |
| 573278cb8be8 | 32.5 s | 28.7 s |
| 845a3c4387b3 | 25.3 s | 22.6 s |
| **total** | **143.4 s** | **127.2 s (−11.3%)** |

- **Peak RSS** flat (±0.5 MB) — the gather-phase peak is the inherent
  live set: planes 67 + training columns 132 + dedup table 64 MiB on
  95755fe16331 (the round's instrumentation established this
  composition; the requested column capacity itself shrank 146 → 132 MiB
  via the precise reservations).

## Effort-7 tier round: property-value budget 256 + kBest hybrid-uint

The default tier took two slower-tier parameters as measured deviations
from libjxl's kSquirrel (see `devlog/2026-12-27-e7-tier-mpv-uint.md`):
`max_property_values` 96 -> 256 and `uint_method` kFast -> kBest. The
A/B on this corpus (interleaved medians, ReleaseFast, 2 cores):

| image | before | after | Δsize | ΔCPU | RSS |
|---|---:|---:|---:|---:|---:|
| 11a5987e3405 | 2,398,103 | 2,388,406 | −0.40% | +7.9% | flat |
| 573278cb8be8 | 2,371,310 | 2,355,643 | −0.66% | +7.7% | flat |
| 845a3c4387b3 | 2,148,712 | 2,138,621 | −0.47% | +6.2% | flat |
| 95755fe16331 | 5,124,281 | 5,116,096 | −0.16% | +6.3% | flat |
| c66d1981bb39 | 71,442 | 70,122 | −1.85% | +18.3% | flat |
| c73843eea746 | 173,685 | 172,111 | −0.91% | +8.1% | flat |
| d985d99c84fd | 1,091,864 | 1,088,417 | −0.32% | +6.5% | flat |
| **total** | **13,379,397** | **13,329,416** | **−0.37%** | **+7.0%** | |

Every image gets smaller; efforts 1-6/8-10 and all non-e7 modes are
byte-identical. The devlog carries the full knob matrix that selected
these two — the rejected candidates (node threshold, entropy-set
upgrades, wider property sets, sampling and group-size changes) measured
either zero ratio, or ratio at a cost that belongs to the e8-e10 ladder
or to the e11 attempt matrix that landed the same day.

## Effort 11: the kTectonicPlate expert tier

`-e 11 --allow-expert-options` (the 2026-12-27 port of cjxl's expert
tier) encodes 2 + 24/20 kGlacier-frame attempts per image and keeps the
smallest codestream; every attempt trains with the previous-channel
reference properties that no e1-e10 tier reaches. Measured on the two
images whose e11 cost fits this round's budget (ReleaseFast, 2 cores;
e9/e10 columns from the tables above):

| image | e7 default | e10 full-training | zig-jxl e11 | cjxl e11 | e11 wall |
|---|---:|---:|---:|---:|---:|
| c66d1981bb39 | 70,122 | 62,653 | **57,787** | 56,888 | 3m33s |
| c73843eea746 | 172,111 | 167,623 | **150,646** | 151,654 | 6m47s |

−7.8% / −10.1% vs the e10 ladder on these two, −0.7%…+1.6% vs cjxl's
own e11 (per-image attempt winners differ), both directions decode
pixel-exactly under the other implementation's tools. The e11 CPU cost
is the cjxl-documented "extreme compute" and scales with the e10 ladder
per attempt; peak RSS stays one attempt's (attempts run sequentially,
each with the encoder's internal lanes).

## Encode performance: the keyed-fill round (bit-identical)

The 2026-12-28 resource round: three bit-exact changes, measured as an
interleaved A/B (best of 2 per image, ReleaseFast, 2-core VM, CPU =
user+sys via wait4; "old" = the effort-7 tier round's build):

| image | type | CPU old | CPU new | ΔCPU | peak RSS old | new | bytes |
|---|---|---:|---:|---:|---:|---:|---:|
| 11a5987e… | photo RGBA | 33.4 s | 27.3 s | −18.3% | 213 MB | 213 MB | identical |
| 95755fe1… | photo RGBA | 44.4 s | 36.0 s | −18.9% | 269 MB | 253 MB | identical |
| d985d99c… | art | 15.1 s | 13.1 s | −12.9% | 116 MB | 116 MB | identical |
| c66d1981… | web art | 1.24 s | 1.19 s | −4.0% | 22 MB | 22 MB | identical |
| c73843ee… | art | 2.86 s | 2.48 s | −13.5% | 41 MB | 41 MB | identical |
| 573278cb… | art | 36.6 s | 30.2 s | −17.6% | 264 MB | 264 MB | identical |
| 845a3c43… | art | 28.4 s | 23.8 s | −16.1% | 220 MB | 220 MB | identical |
| **total** | | **162.0 s** | **134.1 s** | **−17.2%** | | | **13,329,416 B, unchanged** |

What changed (devlogs: `2026-12-28-keyed-chunk-pipelined-fill.md`,
`2026-12-28-inplace-rle-lz77.md`, `2026-12-28-u24-dedup-entries.md`):

- **Keyed chunk-pipelined split-search fill** — the FindBestSplit
  histogram fill (the phase the unfiltered `--profile` histogram and
  the phase timers attribute ~58% of a default-effort encode to) now
  materializes the cell keys `p * max_symbols + t` into a ping-pong
  buffer pair and pipelines the next chunk's key build into the
  histogram pass of the current one (3.4 → 2.2 ns per sample on the
  reference fills; the microbenchmark matrix that established the form
  — including the parity/register-run/prefetch/sorted alternatives and
  their numbers — is in the devlog). Byte-identical: integer
  regrouping only. This is the round's CPU win.
- **In-place RLE materialization** — `ApplyLZ77_RLE`'s accept path
  compacts the token streams inside their own buffers (an accepted run
  of ≥ 3 tokens becomes 2, so the write index never passes the read
  index) instead of allocating a second token block; the hash-chain
  LZ77 methods keep the adopt form. Removes the
  whole-token-block transient of every RLE-accepting histogram pass
  (64 MiB + 15 MiB on the reference photo) and its alloc/copy/free CPU.
- **u24 dedup-table entries** — the gather-phase dedup table packs its
  sample ids 3 bytes wide while they fit (widening to u32 in place if
  an id ever reaches 2^24; the size sequence, which the merge
  semantics depend on, is untouched). −8 MiB (2^23 slots) to −16 MiB
  (2^24) of gather-peak RAM — the only corpus-peak RSS mover of the
  round (the training columns and the stream planes dominate the rest).

Peak RSS is otherwise flat: the keyed fill's 1-2 MB/lane scratch lives
in the split phase, below the gather peak; on images whose entropy
stage previously set the process maximum (RLE firing on a large token
block with a small training set), the in-place form now keeps it under
the gather peak too.
