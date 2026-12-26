# Round 6: float samples (PFM, fp32/fp16) — vs. libjxl v0.12.0

*§20-§24 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

The port was integer-only: PFM (HDR) input was rejected and float-sample
codestreams (bit_depth.floating_point_sample) failed to decode. This
round adds the full libjxl float-sample path (the `cjxl -d 0` PFM shape)
in both directions: `decode` returns integer samples as `.int` and float
samples as `.float` (a `DecodedImage` union now).

## 20. PFM front-end (`src/pnm.zig`)

`readFloat` parses PF/Pf (32-bit IEEE-754, either endianness, rows
bottom-up) into a `FloatPixelBuffer`; `writeFloat` serializes it back
byte-identically to djxl's PFM output (big-endian samples, +1.0 scale).
`isPfm` auto-detects the format, so `jxltool encode in.pfm out.jxl`
needs no switch.

## 21. Float encode (`encoder.encodeFloat`, `float_convert`)

- Every sample is converted to the custom-float bit pattern
  (`enc_modular`'s `float_to_int`): fp32 patterns (bits 32 / exp 8) by
  default, **fp16** (bits 16 / exp 5) with `--float16` — the encoder
  refuses values that are not exactly representable
  (`FloatLosesPrecision`), unlike libjxl which silently quantizes.
- `--resampling N` works on float input: the image is box-downsampled in
  float space exactly like libjxl's encoder (average of the source
  floats, not of the bit patterns) and the frame carries `upsampling=N`.
- Transform guards exactly as `enc_modular.cc` computes them
  (`max_bitdepth = bits + (fp ? 0 : 1)`, level cap 32): **fp32 patterns
  get no RCT and no palette** (libjxl forces `colorspace = 0` —
  `max_bitdepth + 1 > level_max_bitdepth` — and `ForwardPalette` returns
  false for `bitdepth >= 32`); fp16 patterns (bitdepth 16) keep the full
  default pipeline: global/local palettes, the 7-candidate local RCT
  search and responsive squeeze.
- `fwdRctRow` now uses int32 wraparound arithmetic (`+%`/`-%`,
  `PixelAdd`), the exact semantics the C++ compiles to on real targets
  — float bit patterns span the full int32 range and the intermediates
  can overflow.

## 22. Float decode (`decoder.assembleFloatFast` / `assembleUpsampled`)

- `int_to_float` per sample (dec_modular's `IntToF`), PFM-style output:
  no alpha (float extra channels are rejected with
  `UnsupportedFloatSample`, matching the PFM output surface).
- The upsampled pipeline (frame or extra-channel upsampling > 1):
  int→float, then the NLEE upsampler with the CustomTransformData
  weight sets, then raw float output — matching libjxl's dec_modular →
  UpsamplingStage → float output pipeline (integer samples keep the
  dithered/NearestInt conversion).

## 23. CLI

`jxltool encode <in.pfm> <out.jxl> [--float16] [--resampling 2|4|8]
[encode options]` and `jxltool decode <in.jxl> <out.pfm>` (float files
auto-write PFM; integer files still write PNM/PAM).

## 24. Validation (libjxl v0.12.0 cjxl/djxl; `validation/xval_float.sh`)

| Direction | Result |
| --- | --- |
| port fp32 encode (5 images x options matrix: default, gss 0/3, responsive, colorspace 5, odd sizes) -> djxl PFM | values exact (all) |
| port fp16 encode (incl. 520x300 multi-group + palette) -> djxl PFM | values exact (all) |
| port `--resampling 2/4` (lossy box+NLEE) -> port decode == djxl decode | values exact (incl. odd sizes) |
| cjxl fp32 (efforts 3-9, default/`-R 1`) -> port decode == djxl decode | values exact (41 files) |
| port self roundtrips (fp32/fp16, default/responsive) | values exact |
| regression: stills (options matrix), ICC, JPEG transcode (djxl auto-reconstruction), animations | 91/91 |
| `zig build test` | **222 pass** (was 204): +4 PFM IO tests, +5 float_convert tests, +4 float roundtrips, +4 float pixel-buffer/decoder tests |

Notable: **cjxl v0.12.0 itself fails to encode PFM input at efforts 1-2**
(`JxlEncoderProcessOutput failed`, gray or color, any content) — the
low-effort path builds a *fixed* global tree (kThunder→kGradientFixedDC,
kFalcon→kWPFixedDC) that does not support 32-bit float bit patterns — and
it fails intermittently at efforts 3-7 on some content (e.g. a smooth
200x150 float gradient at e7). Those encoder-effort cells are skipped in
the matrix (9 skips); the port encodes every one of those inputs cleanly
(learned trees, no fixed-tree shortcut) and djxl decodes the port's files
value-exactly. On the cells where cjxl does run, the port matches or
beats its size (60x40 HDR gradient: port 9059 B vs cjxl 9231 B at e9).

---

