# Round 5: encoder-side CfL + custom coefficient orders for JPEG recompression (vs. libjxl v0.12.0)

*§15-§19 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

The JPEG transcode path could *decode* cjxl's default-effort files (which
always carry chroma-from-luma maps and custom coefficient orders), but the
port's own encoder wrote zero CfL maps and natural zig-zag orders — the two
libjxl encoder features that are on by default
(`cparams.force_cfl_jpeg_recompression = true`; `ComputeUsedOrders`
customizes orders at every speed tier slower than kFalcon). This round
closes both gaps, so the port's default output now has the same feature
shape as cjxl's and compresses measurably better.

## 15. Encoder-side chroma-from-luma (was: zero maps)

**libjxl**: `ComputeJPEGTranscodingData` (enc_frame.cc) runs the
FindCorrelation tile loop for 444 3-component frames — per 8x8-block tile
it votes, per chroma coefficient, the interval of CfL factors that would
zero the residual (`d_num_zeros` + `FindAvgIndexOfSumMaximum<256>`, with
the `kZeroBiasDefault` zero-threshold and the XYB=false base of 127), then
subtracts the fixed-point `cfl_factor` from every chroma coefficient
(`QCR = QChroma - cfl_factor(Y)` via `RatioJPEG` and the
`scaled_qtable` quant-ratio table) and ships the maps in the ACMetadata
modular streams (ConvertPlaneAndClamp of `cmap.ytox_map`/`ytob_map`).

**Implemented** (`src/vardct/frame_encode.zig`, `TranscodeData`):
- `scaled_qtable`: the transposed (X-table / c-table) 2^11 fixed-point
  ratios, built alongside the existing range check (identical
  construction to the decoder's, so encode/decode share the exact
  semantics).
- `findCorrelation`: the full tile search in f32 — same expression order
  as the C++ (`scaled_m`, `scaled_s`, the [from, to] zero-threshold
  interval, ceil/floor bucket votes, `best_sum > offset_sum + 1`
  activation rule, int8 wraparound for `best == 255`).
- QCR subtraction inside the coefficient extraction loop (integer
  fixed-point, i64 where C++ uses int — identical values wherever the C++
  is defined), per-tile map lookup, and the ACMetadata stream channels 0/1
  now carry the real map tiles over each DC group's tile rect.
- The CfL DC section and the ACMetadata maps the decoder reads were
  already in place (validated against cjxl output in earlier rounds).

## 16. Encoder-side custom coefficient orders (was: used_orders = 0)

**libjxl**: `ComputeUsedOrders` marks the DCT-8 order bucket for
customization (unless the image is < 5x5 blocks in both dimensions);
`ComputeCoeffOrder` gathers per-position zero counts over a 50% block
sample drawn by a fixed-seed xorshift128+ stream
(`{0x94D049BB133111EB, 0xBF58476D1CE4E5B9}`), quantizes them
(`num_zeros / sqrt(64) + 0.1`), stable-sorts positions by
`(count << 16) | index`, and `EncodeCoeffOrders` serializes each channel's
order as a Lehmer-coded permutation (Fenwick-tree `ComputeLehmerCode`,
trailing-zero digit trimming, `kPermutationContexts` histograms built
with a default `HistogramParams`). When the learned order equals the
natural one the bit is cleared again (`is_nondefault`).

**Implemented** (`src/vardct/coeff_order.zig` + `frame_encode.zig`):
- `computeLehmerCode` (lehmer_code.h port), `tokenizePermutation`,
  `encodeCoeffOrders` — the histogram section uses the vendored entropy
  stack with libjxl's default `HistogramParams` (kBest clustering, kRLE
  LZ77, kPrecise).
- `computeCoeffOrder`: the xorshift128+ sampler (reference values
  unit-tested), per-group contiguous channel storage materialized in
  full-grid scan order, and — verbatim — libjxl's shared `ac_offset`
  bookkeeping (it advances only for sampled blocks and indexes every
  channel's storage uniformly; for subsampled layouts this reads beyond
  the channel's written blocks, where libjxl reads whatever the ACImage
  plane holds — this port reads deterministic zeros there, which yields
  equally valid but not bit-identical orders; the orders are transmitted
  either way).
- `TokenizeCoefficients` now takes per-channel scan orders; the AC global
  section writes the computed `used_orders` bitfield followed by the
  permutations; the orders are learned from the *post-CfL* coefficient
  planes exactly like libjxl (CfL runs first, then
  `ComputeAllCoeffOrders`).

## 17. Latent encoder bug fixed (found by the new paths)

`buildAndEncodeHistograms` implements libjxl's
`tokens = std::move(tokens_lz77)` semantics: when LZ77 is adopted the
input token lists are *replaced in place*. The VarDCT transcode path
converted the original lists again for `writeTokens`
(`writeModularStream`) — harmless for every previously-produced file
(LZ77 adoption never triggered for those streams) but a silent
corruption (dangling buffer / plain tokens under LZ77 histograms) once
the new permutation streams triggered adoption. All call sites now pass
and write the same list storage, matching `encoder.zig`'s modular-image
path and libjxl.

## 18. CLI

`jxltool jpeg-transcode` gains `--brotli-effort 0..11` (libjxl
`cparams.brotli_effort`), `--no-cfl` and `--no-coeff-reorder` (A/B
switches for the two new features; both default on, like cjxl).

## 19. Validation (libjxl v0.12.0 cjxl/djxl)

| Direction | Result |
| --- | --- |
| port jpeg-transcode (cfl+orders on) -> djxl JPEG reconstruction + pixel decode | 37/37 files byte-exact, 74/74 checks (fresh 17-file corpus: 444/422/420/440 samplings, gray, progressive, restart markers, 400x300..2100x1400; plus the 20-file unit corpus, incl. two-DQT/Exif/ICC/multi-group) |
| port self roundtrip, all 4 option combinations | 37/37 byte-exact |
| cjxl transcode (efforts 7/9) -> port jpeg-untranscode | 74/74 byte-exact (regression: cjxl's own CfL/orders streams) |
| sizes | port default now matches or beats cjxl default on nearly every file (text_800x600 135315 vs 143058, big_gray 14305 vs 16235, photo_2100x1400_q92_444 959720 vs 963925); vs the old port shape: two_dqt_444 67864 -> 55528 (-18%), text_800x600 143042 -> 135315 (-5%), photo_1024x768_q88_444 157767 -> 156484; on tiny images both cjxl and the new default pay a few bytes of permutation overhead (e.g. baseline_420 1109 -> 1112 vs cjxl 1142) |

Full regression of the unaffected paths (libjxl v0.12.0): stills
encode->djxl 48/48, cjxl stills (efforts 1/9, default/`-R 1`) -> port
decode 32/32 pixel-exact, ICC 3/3.

`zig build test`: **204 tests pass** (was 195): +5 coeff_order unit tests
(Lehmer encode/decode inverse, permutation write/read roundtrip through
the real entropy stack, used_orders=0 shape, xorshift128+ reference
sequence, computeCoeffOrder small/zero/asymmetric cases), +2 transcode
option-matrix tests (all four combinations byte-exact, CfL engages and
helps on a 444 file; subsampled/gray stay correct with every vector),
+2 frame_encode tests (maps engage for 444 and stay empty otherwise;
QCR subtraction is the exact inverse of the decoder's applyCfl).

---

