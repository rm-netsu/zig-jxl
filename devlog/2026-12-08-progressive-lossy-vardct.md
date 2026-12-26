# Round 14: progressive lossy VarDCT (kDCFrame + multi-pass AC)

*§47-§51 of the original CHANGES.md. Landed 2026-12-08 in commit `4d1183f`
("implement progressive lossy VarDCT").*

`cjxl -d D -p` (and `--progressive_dc`, `--qprogressive_ac`,
`--progressive_ac`) files were rejected with `UnsupportedFrameFeatures`
(frame.zig rejected the `kUseDcFrame` flag; the still decoder rejected the
`kDCFrame` frame type; `decodeLossyFrame` rejected `num_passes != 1`) —
and the encoder could not write any of it. Since `-p` auto-enables
`progressive_dc=1` for lossy input (cjxl_main.cc), **every** progressive
lossy file of cjxl was undecodable. This round implements the whole
feature, both directions.

## 47. The DC-frame store and the kDCFrame decode (`codec/decoder.zig`)

- `lossy.DcFrames` (`[4]?DcFramePlanes`): the port of
  `PassesDecoderState::SharedStorage::dc_frames[4]`. A level-L `kDCFrame`
  writes its output into `dc_frames[L-1]`; a frame with `kUseDcFrame`
  reads its DC from `dc_frames[its own dc_level]` (passes_state.cc
  `shared->dc = &dc_frames[dc_level]`, the level-4 rejection included).
- A `kDCFrame` decodes at `DivCeil(image, 8^dc_level)` pixels
  (`ToFrameDimensions`; the level-2 frame of `--progressive_dc 2` is
  1/64-res) — its own TOC geometry, group size and passes.
- **Modular DC frames** (cjxl's `--progressive_dc 1` innermost shape, and
  the single DC frame `-p` writes): decoded with the existing
  `FrameDecoder` channel path (any group size, transforms and the
  3-pass squeeze/progressive shape cjxl's inherited `progressive_mode`
  produces in the DC frame itself), then converted to the XYB DC grid
  exactly like `ModularImageToDecodedRect`: X = ch1·dcq, Y = ch0·dcq,
  B = (ch2+ch0)·dcq with **this frame's** DequantDC values (its DC
  global carries the custom F16 steps).
- **VarDCT DC frames** (the level-1 frame of `--progressive_dc 2`):
  `decodeLossyFrame` with `out_xyb = true` — the frame's render pipeline
  ends before the color conversion, and the raw XYB planes become the DC
  grid (dec_cache.cc's `GetWriteToImage3FStage` position). Such frames
  carry `kUseDcFrame` themselves and take their own DC from
  `dc_frames[dc_level]`.
- The still-decode loop keeps the store alive across frames (like the
  patch reference store) and skips the frame bytes in the main reader.

## 48. kUseDcFrame main frames (`vardct/lossy.zig`)

`decodeLossyFrame` grew a `dc_frames` parameter and the kUseDcFrame path:

- The DC planes are taken verbatim from `dc_frames[dc_level]` (dimension
  check against the frame's block grid; passes_state.cc semantics).
- The DC group sections carry **no VarDCTDC payload** — dec_frame.cc
  `ProcessDCGroup` skips `DecodeVarDCTDC` entirely (the 2-bit
  `extra_precision` lives inside it), the ModularDC streams are empty
  (zero bits, `DecodeGroup`'s `gi.channel.empty()` early return), so the
  section starts directly with the ACMetadata count.
- `quant_dc` stays zero-filled (`ZeroFillImage` of passes_state.cc): the
  AC block contexts all see DC bucket 0, symmetric with the encoder.
- Adaptive DC smoothing is skipped (`FinalizeDC`'s third condition).

## 49. Multi-pass AC decode (`vardct/lossy.zig`, `vardct/ac_coefficient.zig`)

- **AC global**: `num_histograms` is read once, then one
  `used_orders` + `DecodeCoeffOrders` + `DecodeHistograms` group per pass
  (the exact `ProcessACGlobal` loop) — per-pass coefficient orders,
  histogram codes and context maps.
- **AC groups**: one section per `(pass, group)` (`toc.acGroupIndex`),
  each with its own histogram selector and ANS reader, and a per-pass
  nzeros cache (`GroupDecCache::num_nzeroes[i]`). The passes are decoded
  interleaved per varblock into one accumulator block — the order within
  a pass's reader/nzeros state is what matters, and it matches the
  encoder's tokenization order.
- **`decodeACVarBlock`** gained the `shift` parameter of
  `GetBlockFromBitstream` (`shift_for_pass`): the decoded magnitude is
  shifted on the unsigned pattern exactly like libjxl
  (`(magnitude ^ (neg_sign - 1)) << shift` before the ptrdiff_t cast,
  wrapping semantics preserved via `std.math.shl`) and **accumulated**
  (`block[order[k]] += coeff`). Pass 0 of qprogressive codes the halved
  values; pass 1 the residual low bits; progressive's three passes code
  the 2x2 / 3x3 / full coefficient corners (SplitACCoefficients' corner
  semantics — the coefficient-set restriction is implicit in which
  positions the encoder left non-zero).

## 50. The encoder side

- **The DC frame** (`codec/encoder.zig::writeDcFrameXyb`): the quantized
  DC integers as a level-1 modular XYB frame at `xsize_blocks x
  ysize_blocks` — the [Y, X, B−Y] planes carry `data.dc` (B as
  `qb − qy`, integers exactly like the modular-XYB int space), and the
  frame's DequantDC carries the DC dequant steps round-tripped through
  the F16 grid (`F16(step·128)/128`, the `DequantMatricesSetCustomDC`
  round trip). Every decoder therefore reconstructs exactly
  `{X=qx·stepX, Y=qy·stepY, B=qb·stepB}` — the same grid the main
  frame's coefficients were quantized onto, so progressive DC costs no
  DC accuracy vs. the single-pass shape (only the skipped adaptive DC
  smoothing differs; measured: ≤ 1 LSB on the roundtrip tests).
  The frame carries the kDCFrame header shape (no blend/animation/
  save-as-reference fields, `dc_level = 1`, no loop filter — libjxl's
  DC-frame cparams force gaborish/epf off) and the smallest group size,
  like cjxl's.
- **kUseDcFrame main frame**: `FrameFlagsFromParams`' flag, no VarDCTDC
  streams and no `extra_precision` bit in the DC groups.
- **Progressive AC** (`ProgressiveAc` options): the port of
  `SplitACCoefficients` specialized to 8x8 blocks — the pass table of
  both modes (`progressive_passes_dc_vlf_lf_full_ac` 3-pass (2,3,8) for
  `-p`/`--progressive-ac`, `progressive_passes_dc_quant_ac_full_ac`
  2-pass (8, shift 1) for `--qprogressive-ac`), `shift_right_round0` on
  negatives, the residual hand-off between shifted passes, and the
  `InitPasses` header fields (shifts, `num_downsample`,
  `downsample[]`, `last_pass[]` — cjxl's exact 3-pass values {4,2}/{0,1}
  and 2-pass {2}/{0}).
- Tokenization runs per pass over the split planes with per-pass nzeros
  caches; the AC global writes one orders+histogram group per pass (the
  shared learned orders are reused for every pass); the AC group
  sections are written per (pass, group) with each pass's entropy code;
  the TOC accounts `num_passes × num_groups` sections.
- CLI: `-d D -p` maps to `progressive_dc + progressive_ac(.progressive)`
  (cjxl's `-p` semantics for lossy input), plus explicit
  `--progressive-dc 0|1`, `--progressive-ac`, `--qprogressive-ac`.

## 51. Validation (`validation/xval_progressive_lossy.sh`, 85 checks)

| Direction | Result |
| --- | --- |
| cjxl `-d 0.5/1/2/3 -p` x photo/edges/odd/rgb16 → port == djxl | 26/26 float-noise (≤1.4e-5) |
| cjxl `--progressive_dc 1` / `--progressive_dc 2` (2-level pyramid) → port == djxl | 8/8 |
| cjxl `--qprogressive_ac` / `--progressive_ac` → port == djxl | 8/8 |
| cjxl `-p` with `--epf`, `--resampling`, `--photon_noise_iso`, `--patches=1`, `-e 1/10` → port == djxl | 11/11 |
| cjxl 2200x1600 multi-DC-group `-p` / `--progressive_dc 2` → port == djxl | 2/2 |
| port `-d D -p` / `--progressive-dc 1` / `--qprogressive-ac` / `--progressive-ac` x 4 images → djxl == port | 36/36 (djxl accepts every file) |
| port extreme distances (0.3, 15) + patches+`-p` combo on 2200x1600 → djxl == port | 3/3 |
| regressions: plain `-d` / `--epf 3` / `--resampling 2` both directions | 12/12 |
| **Total** | **85/85** |
| regression suites: xval_varblocks 54/54, xval_lossy_pipeline 48/48, xval_progressive (lossless) 42/42, xval_lossy_patches 28/28 | all pass |
| `zig build test` | **327 tests pass** (was 320): +7 — the DC-frame codestream shape (kDCFrame + kUseDcFrame), progressive-DC roundtrip vs the plain encode (≤ 3 LSB), the `-p` 3-pass header fields, the qprogressive 2-pass header fields, multi-pass AC roundtrips == single-pass bit-exact, `-p` multi-group roundtrip, `splitAcCoefficients` split+accumulate == original (both modes, negative values) |

Also in this round: `jxldbg --frames` now walks TOC permutations and
kDCFrame geometries (it previously failed on every `--group_order`/`-p`
file), and `tests_lossy.frameInfos` gained the DC-frame/per-pass fields.

**Remaining documented restrictions** (the lossy *encoder* keeps its
DCT-8-only search — libjxl's `enc_ac_strategy.cc` varblock heuristics are
the not-ported piece): encode-side varblocks/adaptive quant, chroma-
subsampled lossy decode (the pixel path is 444-only), splines, and the
encoder's level-2 DC frame (`--progressive_dc 2` is decode-only in the
port; the decoder handles the full 4-level pyramid).

