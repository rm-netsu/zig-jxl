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
  carrying ICC profiles.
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
| **zig-jxl** | **`-e 7` (default)** | **13,270,173** | **−3.0%** |
| cjxl | `-d 0 -e 9` | 13,311,401 | −2.7% |
| **zig-jxl** | **`-e 9`** | **12,783,486** | **−6.6%** (−4.0% vs cjxl e9) |
| cjxl | `-d 0 -e 10` (max effort) | 12,692,076 | −7.2% |
| zig-jxl | `-e 10` (max effort) | 12,763,962 | −6.7% (+0.6% vs cjxl e10) |
| cjxl | `-d 0 -e 7 -R 1` (squeeze) | 17,615,495 | +28.7% |

Read: zig-jxl's **default** beats cjxl's default on every image; zig-jxl
`-e 9` beats cjxl's `-e 9` by 4% by corpus total (6.1% per-image mean)
and comes within 0.7% of cjxl's 20-50x-slower max effort; at equal max
effort the two implementations are at parity (+0.6% total, per-image
within −0.9%…+2.1%).

Per image (PNG size, then lossless JXL size):

| image | type | PNG | cjxl e7 | zig-jxl e7 | cjxl e9 | cjxl e10 | zig-jxl e9 | zig-jxl e10 |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 28d9c7a7… | photo RGBA | 5,410,279 | 2,386,238 | 2,358,742 | 2,292,118 | 2,263,972 | 2,211,785 | 2,257,458 |
| 6af6ce44… | photo RGBA | 8,735,096 | 5,287,286 | 5,115,651 | 5,259,074 | 5,018,048 | 5,014,882 | 5,017,346 |
| (sample A) | art RGB | 1,813,405 | 1,108,011 | 1,070,423 | 1,063,590 | 1,012,488 | 1,011,606 | 1,010,208 |
| (sample B) | web art RGBA | 140,387 | 81,083 | 69,097 | 75,700 | 63,059 | 63,192 | 62,653 |
| fdff4b67… | art RGBA | 349,759 | 183,968 | 173,885 | 180,181 | 168,197 | 165,989 | 167,623 |
| (sample C) | art RGB | 3,671,974 | 2,413,032 | 2,335,110 | 2,297,640 | 2,192,388 | 2,195,330 | 2,192,453 |
| (sample D) | art RGB | 3,330,507 | 2,224,374 | 2,147,265 | 2,143,098 | 2,065,334 | 2,029,292 | 2,056,221 |

The multi-megapixel images take 13-16 minutes per encode at efforts 9-10
on this machine (see the timing table). The per-image pattern: at equal
max effort the two implementations are at parity (zig-jxl −0.9% on the
web-art image to +2.1% on the noisiest photo, +0.5% geometric mean);
zig-jxl `-e 9` alone matches cjxl's max effort on average (+0.8%
geometric mean, −0.2%…+2.4% per image) and beats cjxl's own `-e 9`
by 1.2-16.7% per image (cjxl's e9 still runs its streaming handicap on
> 8-group images).

Timings (2-core VM, single-threaded encode, ReleaseFast; efforts 9-10
reach ~16 minutes on the multi-megapixel images):

| image | cjxl e7 | zig-jxl e7 | cjxl e10 | zig-jxl e10 |
|---|---:|---:|---:|---:|
| 28d9c7a7… | 6.3 s | 123.1 s | 256.0 s | 793.0 s |
| 6af6ce44… | 9.7 s | 292.0 s | 215.7 s | 649.3 s |
| (sample A) | 3.5 s | 66.6 s | 128.8 s | 454.3 s |
| (sample B) | 0.4 s | 3.9 s | 14.1 s | 47.5 s |
| fdff4b67… | 1.0 s | 8.8 s | 29.0 s | 85.5 s |
| (sample C) | 7.4 s | 175.6 s | 295.1 s | 840.1 s |
| (sample D) | 6.3 s | 129.6 s | 317.1 s | 808.6 s |

## Why zig-jxl beats cjxl at effort 7

cjxl 0.12 routes **lossless efforts 7-9 through the streaming encoder**
(`CanDoStreamingEncoding`: any frame with more than 8 groups) whenever the
image has more than 8 groups: the streaming path encodes per-group local
MA trees (no shared global tree) to keep memory flat, which costs ratio.
Only effort 10 (kGlacier) always takes the classic path with one learned
global tree. zig-jxl always takes the classic path, so:

- 6 of the 7 sample images have > 8 groups → cjxl e7/e9 run handicapped;
  zig-jxl's default beats cjxl's default on every single image
  (−1.1% on the noisiest photo up to −14.8% on the web-art image,
  −5.1% per-image geometric mean, −3.0% by corpus total).
- At equal **max** effort the two implementations are at parity
  (same algorithm family, bit-compatible streams): zig-jxl `-e 10` vs
  `cjxl -d 0 -e 10` land within −0.9%…+2.1% per image (+0.5% mean,
  +0.6% by corpus total).

## Where zig-jxl deviates from libjxl on purpose

1. **Variable predictor set at every effort and frame type** — libjxl's
   `kUndefinedPredictor` ladder trains the MA tree over
   `Predictor::Best` = {Gradient, Weighted} at efforts 4-9, Variable
   only at glacier, Zero for squeeze residuals. zig-jxl always trains
   with the full 14-predictor Variable set: the Best-set output measures
   2.0% (mixed art) to 7.1% (web art) larger than the Variable-set output
   at effort 7, and the Zero-set squeeze output 0.2-0.6% larger than
   Variable — at the cost of a somewhat larger tree and slower training.
2. **Full-pixel tree training** — libjxl samples 50% of pixels
   (`nb_repeats = 0.5`) for tree training; zig-jxl samples every pixel
   (documented in the README's limitations; slower, never worse).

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
  (measured zig-jxl e8: (sample B) 64,768 and fdff4b67… 169,819 —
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
| 28d9c7a7… | photo RGBA | 112.2 s | 61.2 s | 1.83x | 589 MB | 520 MB |
| 6af6ce44… | photo RGBA | 163.9 s | 88.8 s | 1.85x | 679 MB | 628 MB |
| (sample A) | art | 50.5 s | 27.6 s | 1.83x | 330 MB | 271 MB |
| (sample B) | web art | 2.90 s | 1.66 s | 1.75x | 55 MB | 48 MB |
| fdff4b67… | art | 6.64 s | 3.80 s | 1.75x | 98 MB | 87 MB |
| (sample C) | art | 130.3 s | 70.6 s | 1.85x | 680 MB | 585 MB |
| (sample D) | art | 98.1 s | 53.6 s | 1.83x | 619 MB | 540 MB |
| **total** | | **564.6 s** | **306.7 s** | **1.84x** | | |

Decode is unchanged (~2.0-2.7 s per multi-megapixel image, equal to the
baseline within noise): the lossless pipeline is encoder-dominated, and
the encoder's ratio advantage comes from the full 14-predictor Variable
tree trained over every pixel — the optimization round makes that policy
1.8x cheaper instead of trading it away.

What changed (all in `CHANGES.md` §N+9): fused single-pass tree-sample
gathering with dedup-before-append; `FindBestSplit` scratch buffers
hoisted out of the node loop; exact 8-lane `estimateBits`/`FastLog2f`
(the f32 accumulation order is preserved, so split decisions are
bit-identical); a comptime LUT for the `EstimateCost` context scan; an
interior no-edge-cases fast path for training/tokenization/decoding;
exact token-list capacity reservation; the input pixel buffer and the
group-covered full-image planes freed as soon as they are dead.
Two "obvious" wins were measured and rejected as regressions (a fused
all-predictor histogram fill and a single-valued-property skip) — the
code comments at the call sites explain why.
