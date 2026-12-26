# Round 13: the full VarDCT pixel decoder — varblocks (vs. libjxl v0.12.0)

*§40-§46 of the original CHANGES.md. Landed 2026-12-07 in commit `4e68172`
("implement full VarDCT pixel decoder (varblocks)").*

The last big decode-side restriction of the lossy path: the port's VarDCT
pixel decoder was **DCT-8-only** — every cjxl-produced default lossy file
(varblocks, adaptive quantization, EPF) was rejected with
`UnsupportedVarDct`. This round ports the whole varblock machinery: the 27
AC strategies, their transforms, natural coefficient orders, quant tables
and entropy contexts, so **default cjxl lossy files now decode
pixel-exactly** (float-noise agreement with djxl).

## 40. `ac_strategy.zig` (new): the AC strategy image

Port of `ac_strategy.h/cc`: the 27-strategy `AcStrategyType` enum (the raw
values the ACMetadata stream carries), `AcStrategy` with the
covered-blocks/log2 LUTs, and `AcStrategyImage` — one `(type << 1) |
is_first` byte per 8x8 block with 0xFF as the not-yet-set sentinel, so a
varblock marks every covered position (the `!IsFirstBlock()` skip of the
libjxl group loop). `computeNaturalCoeffOrder` ports `CoeffOrderAndLut`
verbatim: the zig-zag generalized to a cx*8 x cy*8 grid that discards the
lines not multiple of the cx/cy ratio. The coefficient layout it implies
(short axis as the array's row stride: `u*H+v` when W <= H, `v*W+u`
otherwise) is exactly what the varblock transforms consume.

## 41. All-strategy transforms (`transform_lossy.zig`)

- `scaledIdct`/`scaledDctForward`: the generic orthonormal-basis scaled
  DCT pair of every block size (mathematically `ComputeScaledIDCT`/
  `ComputeScaledDCT`; bit-identical to the existing DCT-8 port at 8x8 —
  unit-tested).
- `transformToPixels`: the `TransformToPixels` dispatch — plain scaled
  IDCTs for every DCT size up to 256x256 and the special arrangements:
  `IDENTITY` (2x2 arrangement of 4x4 sub-predictions with the shared-DC
  residual sum), `DCT2X2` (the `IDCT2TopBlock` chain), `DCT4X4`
  (2x2 of scaled 4x4s from the shared DCs), `DCT4X8`/`DCT8X4` (two
  sub-blocks from dcs[0]/dcs[1]), `AFV0-3` (`AFVTransformToPixels` with
  the `k4x4AFVBasis` corner IDCT and the two flipped sub-blocks).
  One port bug found by the cjxl cross-validation and fixed: the AFV
  4x4 sub-block's x offset is `(afv_x == 1 ? 0 : 4)` — writing it at 0
  for afv_x=0 corrupted the even-column half of AFV0/AFV2 blocks (the
  error bled one block out through EPF; the bleed initially looked like
  DCT2X2/16x16 failures).
- `lowestFrequenciesFromDC`: the `ReinterpretingDCT` DC -> LLF fill for
  every multi-block size, with the `DCTResampleScales<N/8, N>` tables.
- A latent overflow fixed: `scaledDctForward`'s internal `[1024]f32` scratch
  could not hold 64x64+ grids; it now takes caller scratch (a [1024]f32
  suffices for the 32x32-block DC grids the LLF path uses).

## 42. The full `DequantMatrices` (`quant.zig`)

- `kAcStrategyToQuantTableMap`, the per-table flat offsets and the
  per-strategy offset table (libjxl's `table_offsets_`).
- All 17 library (Libshroom) table parameters
  (`DequantMatricesLibraryDef`): DCT-8, IDENTITY, DCT2X2, DCT4X4,
  16x16/32x32/8x16/8x32/16x32/4X8, AFV, 64x64/32x64/128x128/64x128/
  256x256/128x256 families.
- `QuantEncoding` parse: every codestream mode (library, ID, DCT2, DCT4,
  DCT4X8, AFV, DCT, RAW) with the F16 `*64` seed scaling — cjxl default
  files carry custom DCT-band/AFV/DCT2 tables for the strategies in use,
  which the old RAW-or-default-only reader rejected.
- `ComputeQuantTable`: the weight builders per mode (`GetQuantWeights`
  with the FastPowf `InterpolateVec` arithmetic, `GetQuantWeightsDCT2`,
  the 4x4/4x8 upscales, the AFV corner/4x8/4x4 assembly) and the 1/weights
  dequant values.
- `EnsureComputed(used_acs)`: only the tables of used strategies are
  computed; `DequantMatrices.matrix(kind, c)` serves the per-strategy
  slices the group loop dequantizes with (CfL from the dequantized Y
  applies per coefficient across the whole varblock, `DequantLane`
  semantics).

## 43. Coefficient orders and entropy contexts

- `decodeCoeffOrdersGeneral`: the full `DecodeCoeffOrders` — the 13 order
  buckets shared via `kStrategyOrder`, natural orders materialized for the
  used strategies (`used_acs`), custom Lehmer-coded permutations decoded
  (and discarded) for unused-but-transmitted buckets, all against the flat
  `kCoeffOrderMaxSize` order array.
- `decodeACVarBlock` generalized to varblocks: `size = covered*64`
  coefficients in the strategy's layout, the LLF head
  (`covered_blocks` natural-order positions) skipped in the scan, the
  nzeros prediction context rows filled over the whole covered rectangle
  with the per-varblock average, `ctx_offset` for multi-set AC histograms,
  and the block context keyed by the strategy's order bucket
  (`kStrategyOrder[raw]`) and the varblock's qf value.

## 44. The lossy decoder rework (`lossy.zig`)

- **ACS parse** (`DecodeAcMetadata`): the acs/qf channel entries carry one
  value per *varblock* (top-left position); covered positions are skipped,
  validated (`IsRawStrategyValid`, no overlap through the sentinel image,
  no AC-group or DC-rect overflow) and accumulated into `used_acs`.
- **qf field**: filled only at varblock top-left positions (1 + clamp).
- **AC global**: `DequantMatrices` read + `EnsureComputed`,
  `num_histograms` decoded (1 + bits; **multi-set AC histograms
  supported**) and `decodeCoeffOrdersGeneral` over `used_acs`; the AC
  histograms cover `num_histograms * NumACContexts` contexts.
- **AC groups**: the `histo_selector_bits` per-group histogram selector
  read ahead of the ANS stream, the varblock loop (`bx += llf_x`,
  `!IsFirstBlock` skip), per-channel coefficient decode, dequant with the
  strategy's table + x/b qm multipliers, CfL, `LowestFrequenciesFromDC`
  from the (smoothed) DC grid, `TransformToPixels` and clipped pixel
  writes. Scratch buffers sized for the largest varblock (32x32 blocks).
- **DC extra precision** (`DecodeVarDCTDC`): the 2-bit
  `extra_precision` scales the DC dequant step by 1/(1<<ep) (DequantDC's
  `mul`); adaptive DC smoothing keeps the unscaled MulDC factors exactly
  like dec_frame.cc.
- **DC buckets from the raw quantized ints** (bug fix): the threshold-scan
  buckets are now computed from the VarDCTDC channel ints before the CfL
  reconstruction, like libjxl's `DequantDC` — the previous float
  round-trip was wrong whenever the CfL DC base correlations are nonzero
  (cjxl default lossy files).
- **`has_tree == 0` frames** supported: per-stream local MA trees (cjxl
  writes this shape on multi-group default-lossy encodes).
- **`all_default` frame headers** (`FrameHeader.read`): the full
  `visitor->SetDefault()` default set — VarDCT regular frame, XYB, x_qm 3
  / b_qm 2, 1 pass, LoopFilter gab+epf_iters 2, is_last — the header
  cjxl writes when every field matches the defaults.
- **Double-free fix**: `decodeLossyFrame`'s `errdefer`+`defer` pairs
  double-freed `qf_field`/`quant_dc_buckets`/`dc`/`xyb` on the error path
  (a pre-existing bug masked by the DebugAllocator crash on any
  post-allocation rejection); single `defer`s now handle both paths.

## 45. EPF sigma for varblocks (`epf.zig`)

`computeSigma` (general `ComputeSigma`): non-first covered positions are
skipped, and each varblock fills the sigma of its whole covered rectangle
from its top-left quant value and each covered position's own sharpness.

## 46. Validation (`validation/xval_varblocks.sh` + `make_streaming.c`)

| Direction | Result |
| --- | --- |
| cjxl `-d 0.5/1/2/5` x 7 images (photo/edges/text/odd/gray/16-bit/smooth) -> port == djxl | 28/28 pixel-exact (max diff 1.4e-6..7.5e-6) |
| cjxl `-d 1 -e 1..10` (photo, edges) -> port == djxl | 14/14 pixel-exact |
| cjxl `--epf 0..3` with varblocks -> port == djxl | 4/4 pixel-exact |
| cjxl `--resampling 2/4`, `--photon_noise_iso`, combos, odd sizes -> port == djxl | 5/5 pixel-exact |
| cjxl `--patches=1` (lossy patches + varblocks) -> port == djxl | 1/1 pixel-exact |
| streaming-API files (`JXL_ENC_FRAME_SETTING_BUFFERING=2`; num_histograms=4, produced by `make_streaming.c`) -> port == djxl | 2/2 pixel-exact |
| port `-d 1` self roundtrip + djxl decode | 2/2 |
| **Total** | **56/56** |
| regression: xval_lossy_pipeline 48/48, xval_lossy_patches 28/28 (F check updated: default cjxl lossy now decodes == djxl), xval_patches 43/43, xval_patch_regression 82/82, xval_jpeg_cfl 160/160, xval_regression 85/85, xval_icc 14/14, xval_float 96/0, xval_effort 43/0, xval_progressive 42/0, xval_anim_decode/encode | all pass |
| `zig build test` | **320 tests pass** (was 308): +4 ac_strategy (LUTs, image roundtrip, natural-order permutation + LLF head, DCT-8 parity with the old zig-zag port), +2 dequant-matrices (library values match the DCT-8 port; all-strategy compute sanity), +2 general coeff orders (natural fills incl. 256x256; DCT-8 custom stream parity), +4 transforms (scaled DCT roundtrips of every size, scaledIdct == dct8Inverse at 8x8, transformToPixels roundtrips, lowestFrequenciesFromDC) |

Also fixed in this round: `scaledDctForward`'s scratch overflow (41), the
stale build/test paths in the older validation scripts (the reference
cjxl/djxl location and the port path are now `ROOT`-relative; the scripts
run from any checkout), and `envIsSet` (dead code that used a removed
std API; replaced with a `debug_acs` module flag).

**Remaining documented restrictions** (the lossy *encoder* keeps its
DCT-8-only search — libjxl's `enc_ac_strategy.cc` varblock heuristics are
the not-ported piece): encode-side varblocks/adaptive quant, chroma-
subsampled lossy decode (the pixel path is 444-only), splines, kDCFrame
progressive DC, multi-pass lossy.

---

