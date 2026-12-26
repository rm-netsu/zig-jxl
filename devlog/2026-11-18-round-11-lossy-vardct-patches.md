# Round 11: lossy VarDCT patches (vs. libjxl v0.12.0)

*§36 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

The VarDCT half of the patch dictionary — the last piece of the
`--patches` feature this port did not implement. In libjxl the lossy
patch path lives in `enc_heuristics.cc` (`LossyFrameHeuristics`:
`FindBestPatchDictionary(opsin, ..., is_xyb=true)` on the raw XYB opsin
image, then `PatchDictionaryEncoder::SubtractFrom` before gaborish) and
on the decoder side in the render pipeline (`dec_cache.cc` order:
gaborish -> EPF -> **patches** -> upsampling -> XYB-to-linear). This
round adds the whole carrier path around it — the port had no
general-purpose lossy VarDCT at all (only the JPEG-transcode subset):

## 36. Lossy VarDCT frames with patches (encoder + decoder)

**New modules**:

- *`vardct/opsin.zig`* — the XYB color space: `linearRgbToXyb`
  (`enc_xyb.cc` OpsinAbsorbance + cube roots + the `(m0-m1)/2` mixing)
  and `xybToLinearRgb` (`dec_xyb-inl.h` XybToRgb with the spec inverse
  matrix, FMA chains preserved), the exact sRGB EOTF pair, the frozen
  matrices/biases of `cms/opsin_params.h` and `kDefaultQuantBias`.
- *`vardct/transform_lossy.zig`* — the spec "scaled" DCT-8 pair
  (`dct_for_test.h` convention: DC = block mean, blocks in the JXL
  transposed layout `block[8u+v]`), the gaborish filters (decoder: the
  normalized 3x3 kernel of `stage_gaborish.cc` with mirror borders;
  encoder: the 5x5 `GaborishInverse` kernel of `enc_gaborish.cc` with
  the WeightsSymmetric5 tap layout of `convolve_symmetric5.cc`),
  `AdjustQuantBias` (`quantizer-inl.h`), and the default Libshroom
  DCT-8 quant weights (`DequantMatricesLibraryDef::DCT` bands through
  `GetQuantWeights` — with libjxl's `FastPowf` ported
  operation-for-operation so the computed table matches djxl's).
- *`vardct/lossy.zig`* — the frame encoder and pixel decoder:

**Encoder** (`encoder.encodeLossy`, CLI `encode -d D`, cjxl `-d`):
sRGB integer RGB input -> linear -> XYB opsin planes -> patch search
(`findTextLikePatchesXyb`: the is_xyb=true branch — XYB similarity
weights {30,3,1}, quantization steps {0.01615, 0.08875, 0.1922}) ->
`packPatchesXyb` (bin-packing + the `enc_modular.cc` XYB modular
quantization: the distance-scaled `enc_factors {65536/(1+23d),
4096/(1+14d), 4096/(1+14d)}` F16-round-tripped like the DequantDC
field, the [Y, X, B-Y] channel order, `trunc(v*factor + 0.5)` rounding)
-> float kAdd subtraction on the opsin planes -> gaborish compensation
-> per-block DCT-8 with DC split off (`AddVarDCTDC` quantizer:
`InitialQuantDC`, `Quantizer::ComputeGlobalScaleAndQuant` +
`SetQuant`'s constant quant field q = 0.79/d — libjxl's simple branch,
not Butteraugli) -> AC quantization against the Libshroom weights,
serialized as a **RAW quant table** (den 2^-16, exactly representable in
F16). The patch reference frame is a `kReferenceOnly` modular XYB frame
(slot 3, saved before the color transform, custom DequantDC) carrying
the [Y,X,B-Y] planes; the main frame is kVarDCT/XYB with `kPatches`,
gaborish on, EPF off, adaptive DC smoothing on, zero-base CfL DC header
(no chroma-from-luma — legal, simpler, and the file stays djxl-valid).
Coefficients reuse the transcode machinery (orders, contexts, ANS).

**Decoder** (`lossy.decodeLossyFrame`, wired into `codec/decoder.zig`):
DC global (patch dictionary first) -> DC groups (VarDCTDC with the
CfL-DC-aware `DequantDC` of `compressed_dc.cc`, ACMetadata with the
CfL maps / ACS / quant field / EPF sharpness) -> `AdaptiveDCSmoothing`
-> AC global (RAW or all-default library tables, custom orders,
histograms) -> AC groups (8x8 `DecodeACVarBlock` reuse) -> dequant
(`DequantBlock`: bias correction, per-channel qm multipliers
`pow(1/1.25, qm_scale-2)` of `dec_cache.h`, CfL restore from the
dequantized Y block) -> DC -> IDCT-8 -> gaborish -> **patches**
(`PatchDictionary.applyToFloatImage`, the render-pipeline stage order)
-> XYB-to-linear. Output: sRGB-encoded PNM (exact inverse EOTF) or
`--linear` PFM. The frame-loop now also accepts the XYB modular patch
reference frames ahead of the VarDCT frame (`storePatchReference`
reconstructs X = ch1*dcq, Y = ch0*dcq, B = (ch2+ch0)*dcq from the
frame's own DequantDC — `ModularImageToDecodedRect`).

**Bug fixes in shared code found by the new paths**:
- `LoopFilter.read` hardcoded `nonserialized_is_modular = true`: VarDCT
  frame headers misparsed (the `epf_sharp_custom` bit and the modular
  sigma F16). Now threaded through like libjxl.
- The modular DC global now parses custom DequantDC values (needed by
  the XYB patch reference frames; everything else wrote all-default).

**Restrictions** (documented): RGB input only (no gray/alpha lossy),
DCT-8 only, EPF off, no noise/splines/upsampling, single pass. Default
cjxl lossy output (varblocks > 8x8, EPF, adaptive quantization) is
rejected with `UnsupportedFrameFeatures`; the DCT-8-only cjxl subset
(`cjxl -d D -e 1 --epf 0 [--gaborish 0] [--patches=1]`) decodes.

**Validation** (`validation/xval_lossy_patches.sh`, 30/30; libjxl
v0.12.0 cjxl/djxl, linear PFM compared with
`djxl --color_space=RGB_D65_SRG_Rel_Lin`):

| Direction | Result |
| --- | --- |
| port `-d 0.5/1/3 --patches=1` (256x256, 777x403 multi-group) -> port decode == djxl | max abs diff <= 1.6e-5 (float noise; identical pipeline) |
| port `--patches=0` (no-patch negative) -> djxl | same agreement |
| port 16-bit `-d 1 --patches=1` -> djxl | same agreement |
| port patches effectiveness | 1348 vs 14396 B (256x256, -91%), 1749 vs 16471 B (multi-group, -90%), 1278 vs 5249 (d=3, -76%) |
| 8-bit PPM port vs djxl (djxl dithers) | max +-1 LSB, 0 pixels beyond |
| cjxl `-d 1 -e 1 --epf 0` files (--patches=0/1, --gaborish 0/1) -> port decode == djxl | max abs diff <= 4.9e-6 |
| default cjxl lossy (varblocks+EPF) | rejected (documented restriction) |
| regression: `xval_patches.sh` 43/43, `xval_patch_regression.sh` 82/82, `xval_effort.sh` (62 checks run) all pass | no regressions |
| `zig build test` | 292 tests pass (was 285; +7 lossy tests: gradient quality, patch roundtrip exactness, codestream shape, effectiveness, gray/alpha/distance rejections, distance monotonicity, linear output) |

---

