# Round 10: float-sample (binary16) patches (vs. libjxl v0.12.0)

*§35 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

The last sample-format gap of the patch dictionary: libjxl's
`enc_modular.cc` gate for the patch search is
`metadata.bit_depth.bits_per_sample <= 16` — which does not mean
"integer up to 16 bits" but *any* format up to 16 bits per sample,
**including 16-bit float (binary16)**. cjxl's CLI cannot even write fp16
samples (no `--float16` flag), but the libjxl encoder API can
(`JxlEncoderAddImageFrame` with `JXL_TYPE_FLOAT16` +
`exponent_bits_per_sample = 5`), and its patch search runs there. The
port rejected the whole float domain before this round: the decoder
failed with `UnsupportedFloatSample` and the encoder gate returned
early on `.float` input.

## 35. fp16 reference patches, encoder and decoder

**Implemented** (on top of the §34 integer patch path):

- *Shared sample format* (`patches/dictionary.zig`): `SampleFormat`
  (bits / exp_bits / floating) plus the two conversions every patch
  site needs — `sampleToFloat` (integers scale by 1/maxval like
  `ConvertFromExternal`; float patterns go through the bit-exact
  `int_to_float` port) and `floatToSample` (integers: clamp01, x maxval,
  round-to-nearest-even, clamp; float patterns: `float_to_int`, which
  errors on values not exactly representable — the same failure libjxl
  reports from `enc_modular.cc`).
- *Decoder* (`codec/decoder.zig`): `storePatchReference` converts the
  reference frame's planes per channel — fp16 patch frames carry bit
  patterns, now turned into floats via `int_to_float` instead of the
  integer `v/maxval` scaling. `applyPatches` dropped the
  `UnsupportedFloatSample` rejection: the affected rows convert
  pattern→float, blend with the same `PerformBlending` math, and the
  write-back converts with `float_to_int` — exact for lossless files,
  since residual + content reproduces the original pattern bit-for-bit.
  Per-channel formats come from the metadata bit depths (color channels
  and extra channels each carry their own).
- *Encoder* (`codec/encoder.zig`): the `tryPatches` gate now follows
  libjxl exactly — `bits_per_sample <= 16` whatever the format, so
  binary16 (16/5) passes and fp32 (32 > 16) stays excluded, like
  libjxl. The search runs on the float view of the pattern planes (the
  actual sample values, exactly libjxl's float `Image3F` domain); the
  patch reference frame is written with the pattern width as the
  modular bit depth and inherits the codestream's float metadata;
  `subtractFrom` does the subtraction in float space and converts the
  residual back with `float_to_int`.
- *Search* (`patches/enc_patches.zig`): `findTextLikePatches` /
  `packPatches` take the `SampleFormat`. Float patches keep the raw f32
  difference bits in `fpixels`; `packPatches` converts them to the
  [bits]/[exp_bits] patterns of the reference image — the exact point
  where libjxl's patch-frame `float_to_int` fails on unrepresentable
  differences, so hostile inputs error out identically (after dedup and
  the size filters, matching libjxl's failure stage).
- *Animation decoder* (`codec/animation.zig`): float-sample animations
  are still out of scope (integer-only pipeline), but they are now
  rejected with `UnsupportedFloatSample` up front instead of silently
  scaling bit patterns into garbage.

**Behavior parity with libjxl v0.12.0** (all verified against a
reference build):

- fp16 text-like encode with patches is lossless and the file decodes
  in djxl value-exactly; on the 256x256 corpus the port's files are
  smaller than the API encoder's (384 B vs 430 B).
- Files produced by the libjxl API (patches on/off, efforts 5-9)
  decode identically in this port and in djxl.
- Hostile fp16 input (every sample fp16-exact but the glyph/background
  difference, 1 - 2^-13 = 8191 * 2^-13, needs 13 significant bits):
  both encoders fail the whole encode at default settings (libjxl:
  `float_to_int` "losing precision" inside the patch-reference-frame
  encode; the port: `FloatLosesPrecision` from `packPatches`), and both
  succeed with patches disabled.
- fp32 input never enters the patch search (32 > 16), same as libjxl.

**Validation** (`validation/xval_patches_float.sh` +
`gen_fp16_patch_images.py` + `compare_pfm.py`, 32/32 checks; reference
files produced with `scripts/make_fp16_patches.c` against the local
libjxl shared library — cjxl cannot write these files):

| Direction | Result |
| --- | --- |
| port `--float16 --patches=1` (RGB / gray / 640x400 multi-group) -> self + djxl | value-exact, patches shrink 694->384 B (RGB), 621->384 (gray), 2457->1141 (big) |
| port `--float16` effort ladder (5/6/7/9) -> djxl | value-exact; patches auto-on at >= 7 (384 < 1691 B at e5) |
| port `--float16 --patches=1` x options (group shifts 0/3, `-p`, `-p`+gss0, colorspace, `-e 10`) -> self + djxl | value-exact |
| libjxl API fp16 (patches 1/0, e5/e7/e9) -> port decode == djxl decode | identical output; the libjxl files are lossless (checked vs source) |
| hostile fp16: port `--patches=1` / default | encode fails (FloatLosesPrecision) — same as libjxl; `--patches=0` succeeds (both) |
| fp32 `--patches=1` | search skipped, single frame, roundtrip exact |
| regression: `xval_patches.sh` 43/43, `xval_patch_regression.sh` 82/82 | all pixel-exact |
| `zig build test` | 278 tests pass (was 269; +9 fp16 patch tests: roundtrips RGB/gray/default-effort/progressive+responsive, codestream shape, effectiveness, hostile failure, fp32 skip) |

---

